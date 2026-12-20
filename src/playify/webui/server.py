"""HTTP + WebSocket server for the Playify Web UI."""

from __future__ import annotations

import asyncio
import hmac
import json
import logging
import os
import time
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

from aiohttp import WSMsgType, web

from . import actions as actions_module
from . import lyrics_service, metrics, thumbnails
from . import snapshot as snapshot_module
from ..services import error_feed, stats
from .access import (
    connected_channels,
    ensure_member,
    needs_member_fetch,
    resolve_session,
    resolve_sessions,
    user_voice_targets,
    voice_targets_public,
    VoiceSession,
)
from .config import OAUTH_STATE_COOKIE, SESSION_COOKIE
from .context import WebUIContext
from .devices import Devices
from .oauth import OAuthError
from .security import (
    InvalidToken,
    build_session_payload,
    new_state_token,
)
from .snapshot import build_snapshot

logger = logging.getLogger("playify.webui")

STATIC_DIR = Path(__file__).resolve().parent / "static"

#: Actions that hit the network (and therefore yt-dlp) get a stricter cooldown.
_HEAVY_ACTIONS = {"play", "join"}
_HEAVY_COOLDOWN = 1.0
_DEFAULT_COOLDOWN = 0.25
_rate_limits: dict[tuple[int, str], float] = {}
# Open websocket connections, for /metrics.
_ws_connections = 0

CSP = (
    "default-src 'self'; "
    "img-src 'self' https: data:; "
    "style-src 'self'; "
    "script-src 'self'; "
    "connect-src 'self' ws: wss:; "
    "media-src 'self' https:; "
    "font-src 'self'; "
    "base-uri 'none'; "
    "form-action 'self'"
)


class ApiError(Exception):
    def __init__(self, status: int, error: str, message: str = "") -> None:
        super().__init__(message or error)
        self.status = status
        self.error = error
        self.message = message or error


# ---------------------------------------------------------------------------
# Middlewares
# ---------------------------------------------------------------------------


@web.middleware
async def error_middleware(request: web.Request, handler):
    try:
        return await handler(request)
    except ApiError as exc:
        return web.json_response(
            {"ok": False, "error": exc.error, "message": exc.message}, status=exc.status
        )
    except web.HTTPException:
        raise
    except asyncio.CancelledError:
        raise
    except Exception:  # pragma: no cover - safety net
        logger.exception("Unhandled error while serving %s %s", request.method, request.path)
        return web.json_response(
            {"ok": False, "error": "internal_error", "message": "Something went wrong."},
            status=500,
        )


@web.middleware
async def hardening_middleware(request: web.Request, handler):
    response = await handler(request)
    response.headers.setdefault("X-Content-Type-Options", "nosniff")
    response.headers.setdefault("Referrer-Policy", "no-referrer")
    response.headers.setdefault(
        "Permissions-Policy", "camera=(), microphone=(), geolocation=()"
    )
    if request.path.startswith(("/api", "/auth")):
        response.headers.setdefault("Cache-Control", "no-store")
    if isinstance(response, web.Response) and response.content_type == "text/html":
        response.headers.setdefault("Content-Security-Policy", CSP)
    return response


# ---------------------------------------------------------------------------
# Request helpers
# ---------------------------------------------------------------------------


def _origin(request: web.Request, ctx: WebUIContext) -> str:
    config = ctx.config
    if config.base_url:
        return config.base_url
    scheme = request.scheme
    host = request.host
    if config.trust_proxy:
        scheme = request.headers.get("X-Forwarded-Proto", scheme)
        host = request.headers.get("X-Forwarded-Host", host)
    return f"{scheme}://{host}"


def _is_same_origin(request: web.Request, ctx: WebUIContext) -> bool:
    if ctx.config.allow_any_origin:
        return True
    origin = request.headers.get("Origin")
    if not origin:
        return True  # Non-browser client (or same-origin browser GET).
    try:
        parsed = urlparse(origin)
    except ValueError:
        return False
    allowed = {request.host.lower()}
    if ctx.config.base_url:
        allowed.add(urlparse(ctx.config.base_url).netloc.lower())
    if ctx.config.trust_proxy:
        forwarded = request.headers.get("X-Forwarded-Host")
        if forwarded:
            allowed.add(forwarded.split(",")[0].strip().lower())
    return (parsed.netloc or "").lower() in allowed


def _dev_session(ctx: WebUIContext) -> dict[str, Any] | None:
    user_id = ctx.config.dev_bypass_user_id
    if not user_id:
        return None
    now = int(time.time())
    return {
        "sub": str(user_id),
        "name": "Local developer",
        "username": "developer",
        "avatar": "",
        "iat": now,
        "exp": now + ctx.config.session_ttl,
        "dev": True,
    }


def session_from_request(request: web.Request, ctx: WebUIContext) -> dict[str, Any] | None:
    authorization = request.headers.get("Authorization", "")
    if authorization.startswith("Bearer "):
        return request.app["devices"].authenticate(authorization[7:])
    token = request.cookies.get(SESSION_COOKIE)
    if token:
        try:
            payload = ctx.signer.loads(token, max_age=ctx.config.session_ttl)
        except InvalidToken:
            payload = None
        if payload and payload.get("sub"):
            return payload
    return _dev_session(ctx)


def require_session(request: web.Request, ctx: WebUIContext) -> dict[str, Any]:
    payload = session_from_request(request, ctx)
    if payload is None:
        raise ApiError(401, "unauthenticated", "Sign in with Discord to continue.")
    return payload


def _user_id(payload: dict[str, Any]) -> int:
    try:
        return int(payload.get("sub") or 0)
    except (TypeError, ValueError):
        raise ApiError(401, "unauthenticated", "Invalid session.") from None


def _guild_id(value: Any) -> int:
    try:
        guild_id = int(value)
    except (TypeError, ValueError):
        raise ApiError(400, "invalid_guild", "Missing or invalid guild id.") from None
    if guild_id <= 0:
        raise ApiError(400, "invalid_guild", "Missing or invalid guild id.")
    return guild_id


def _profile(payload: dict[str, Any]) -> dict[str, Any]:
    """Display data from the OAuth session, used when the member cache is cold."""
    return {
        "name": payload.get("name") or payload.get("username") or "",
        "avatar": payload.get("avatar") or "",
    }


def _known_guild(ctx: WebUIContext, guild_id: int) -> Any:
    """The guild object if Playify is actually in it (``None`` otherwise)."""
    bot = ctx.bot
    get_guild = getattr(bot, "get_guild", None)
    if callable(get_guild):
        guild = get_guild(guild_id)
        if guild is not None:
            return guild
    for guild in getattr(bot, "guilds", None) or []:
        try:
            if int(getattr(guild, "id", 0) or 0) == int(guild_id):
                return guild
        except (TypeError, ValueError):  # pragma: no cover - defensive
            continue
    return None


def access_denial(ctx: WebUIContext, user_id: int, guild_id: int) -> tuple[str, str]:
    """Explain *why* access is denied, with an actionable message."""
    if _known_guild(ctx, guild_id) is None:
        return (
            "unknown_guild",
            f"Playify is not in a server with id {guild_id}. Reload the page: an old or "
            "truncated server id was sent to the bot.",
        )
    channels = connected_channels(ctx.bot)
    playing_here = next(
        (channel for channel in channels if str(channel.get("guild_id")) == str(guild_id)),
        None,
    )
    if not channels:
        return (
            "bot_not_in_voice",
            "Playify is not connected to any voice channel right now. "
            "Start a song with /play in Discord and the panel will unlock on its own.",
        )
    if playing_here is None:
        # The bot is connected *somewhere*, just not in this guild: name the
        # places so the message is actionable instead of mysterious.
        places = ", ".join(
            f"#{channel.get('channel_name') or 'voice'} in {channel.get('guild_name') or 'another server'}"
            for channel in channels[:3]
        )
        suffix = "" if len(channels) <= 3 else f" (+{len(channels) - 3} more)"
        return (
            "bot_not_in_this_server",
            f"Playify is not in a voice channel in this server right now — it is "
            f"playing in {places}{suffix}. Join that channel there to use the panel, "
            "or run /play in a voice channel here to start playing in this server.",
        )
    channel_name = playing_here.get("channel_name") or "voice"
    return (
        "not_in_channel",
        f"Join the voice channel “{channel_name}” to control the player.",
    )


def require_access(ctx: WebUIContext, payload: dict[str, Any], guild_id: int):
    """Resolve the visitor's voice session, with a precise reason when refused."""
    user_id = _user_id(payload)
    profile = _profile(payload)
    sessions = resolve_sessions(ctx.bot, user_id, profile)
    for session in sessions:
        if session.guild_id == guild_id:
            return session

    # Stale/truncated guild id in the page (browsers cannot represent 19-digit
    # snowflakes exactly): if the visitor has exactly one eligible session, that
    # is obviously the one they mean, so use it instead of failing.
    if _known_guild(ctx, guild_id) is None and len(sessions) == 1:
        logger.info(
            "Web UI: unknown guild %s for user %s, falling back to guild %s",
            guild_id,
            user_id,
            sessions[0].guild_id,
        )
        return sessions[0]

    reason, message = access_denial(ctx, user_id, guild_id)
    logger.info(
        "Web UI access denied (%s) for user %s in guild %s — bot voice channels: %s",
        reason,
        user_id,
        guild_id,
        [channel.get("channel_name") for channel in connected_channels(ctx.bot)],
    )
    raise ApiError(403, reason, message)


def _check_rate_limit(user_id: int, action: str) -> None:
    now = time.monotonic()
    cooldown = _HEAVY_COOLDOWN if action in _HEAVY_ACTIONS else _DEFAULT_COOLDOWN
    key = (user_id, action)
    last = _rate_limits.get(key, 0.0)
    if now - last < cooldown:
        raise ApiError(429, "rate_limited", "Slow down a little!")
    _rate_limits[key] = now
    if len(_rate_limits) > 4096:  # pragma: no cover - long-running instances
        _rate_limits.clear()


async def read_json(request: web.Request) -> dict[str, Any]:
    try:
        body = await request.json()
    except (json.JSONDecodeError, ValueError):
        raise ApiError(400, "invalid_json", "Expected a JSON body.") from None
    if not isinstance(body, dict):
        raise ApiError(400, "invalid_json", "Expected a JSON object.")
    return body


def _guild_state(guild_id: int) -> Any:
    from ..core import get_guild_state

    return get_guild_state(guild_id)


def _asset_url(asset: Any) -> str:
    url = getattr(asset, "url", None)
    return str(url) if url else ""


def _bot_public(ctx: WebUIContext) -> dict[str, Any]:
    user = getattr(ctx.bot, "user", None)
    return {
        "name": getattr(user, "name", None) or "Playify",
        "avatar": _asset_url(getattr(user, "display_avatar", None)),
    }


def _set_cookie(response: web.Response, name: str, value: str, *, max_age: int, ctx: WebUIContext) -> None:
    response.set_cookie(
        name,
        value,
        max_age=max_age,
        httponly=True,
        samesite="Lax",
        secure=ctx.config.secure_cookie,
        path="/",
    )


# ---------------------------------------------------------------------------
# Handlers
# ---------------------------------------------------------------------------


async def handle_index(request: web.Request) -> web.Response:
    response = web.FileResponse(STATIC_DIR / "index.html")
    response.headers["Content-Security-Policy"] = CSP
    response.headers["Cache-Control"] = "no-cache"
    return response


async def handle_health(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    return web.json_response(
        {
            "status": "ok",
            "uptime": round(time.time() - ctx.started_at, 1),
            "oauth": ctx.config.oauth_configured,
        }
    )


async def handle_login(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    if not ctx.config.oauth_configured:
        raise ApiError(
            503,
            "oauth_not_configured",
            "Discord OAuth is not configured on this instance.",
        )
    state = new_state_token()
    response = web.HTTPFound(
        ctx.oauth.authorize_url(ctx.config.redirect_uri(_origin(request, ctx)), state)
    )
    _set_cookie(response, OAUTH_STATE_COOKIE, state, max_age=ctx.config.oauth_state_ttl, ctx=ctx)
    raise response


async def handle_callback(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]

    error = request.query.get("error")
    if error:
        logger.info("Discord OAuth was cancelled or refused: %s", error)
        raise web.HTTPFound("/?error=oauth_cancelled")

    code = request.query.get("code") or ""
    state = request.query.get("state") or ""
    cookie_state = request.cookies.get(OAUTH_STATE_COOKIE) or ""
    if not code or not state or not cookie_state or not hmac.compare_digest(state, cookie_state):
        raise ApiError(400, "invalid_state", "The login attempt expired. Please try again.")

    try:
        access_token = await ctx.oauth.exchange_code(code, ctx.config.redirect_uri(_origin(request, ctx)))
        user = await ctx.oauth.fetch_user(access_token)
    except OAuthError as exc:
        logger.warning("Discord OAuth failed: %s", exc)
        raise web.HTTPFound("/?error=oauth_failed") from exc

    payload = build_session_payload(user, ctx.config.session_ttl)
    response = web.HTTPFound("/")
    _set_cookie(response, SESSION_COOKIE, ctx.signer.dumps(payload), max_age=ctx.config.session_ttl, ctx=ctx)
    response.del_cookie(OAUTH_STATE_COOKIE, path="/")
    logger.info("Web UI login for %s (%s)", payload.get("name"), payload.get("sub"))
    raise response


async def handle_logout(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin", "Cross-origin request blocked.")
    response = web.json_response({"ok": True})
    response.del_cookie(SESSION_COOKIE, path="/")
    return response


async def handle_device_link(request):
    ctx = request.app["ctx"]
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin")
    payload = require_session(request, ctx)
    if payload.get("dev") or not request.cookies.get(SESSION_COOKIE) or request.headers.get("Authorization"):
        raise ApiError(403, "browser_login_required")
    _check_rate_limit(_user_id(payload), "device_link")
    try:
        code = request.app["devices"].issue(payload)
    except ValueError as exc:
        raise ApiError(429, "too_many_links") from exc
    return web.json_response({"ok": True, "code": code, "expires_in": 300})


async def handle_device_redeem(request):
    body = await read_json(request)
    code = body.get("code")
    if not isinstance(code, str) or len(code) > 128:
        raise ApiError(400, "invalid_code")
    token = await request.app["devices"].redeem(code)
    if not token:
        raise ApiError(401, "invalid_code", "Pairing code expired or already used.")
    return web.json_response({"ok": True, "token": token})


async def handle_device_revoke(request):
    ctx = request.app["ctx"]
    payload = require_session(request, ctx)
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin")
    authorization = request.headers.get("Authorization", "")
    if authorization.startswith("Bearer "):
        await request.app["devices"].revoke(token=authorization[7:])
    elif request.cookies.get(SESSION_COOKIE) and not payload.get("dev"):
        await request.app["devices"].revoke(user=str(_user_id(payload)))
    else:
        raise ApiError(403, "browser_login_required")
    for event in request.app["presence_events"]:
        event.set()
    return web.json_response({"ok": True})


async def handle_presence(request):
    ctx = request.app["ctx"]
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin")
    require_session(request, ctx)
    ws = web.WebSocketResponse(heartbeat=25, max_msg_size=1024)
    await ws.prepare(request)
    changed = asyncio.Event()
    request.app["presence_events"].add(changed)
    async def push():
        previous = None
        while not ws.closed:
            changed.clear()
            identity = session_from_request(request, ctx)
            if identity is None:
                await ws.close(code=4001, message=b"Sign in again")
                return
            data = {"sessions": [s.public() for s in resolve_sessions(ctx.bot, _user_id(identity), _profile(identity))],
                    "voice_targets": voice_targets_public(ctx.bot, _user_id(identity))}
            if data != previous:
                await ws.send_json({"type": "presence", **data})
                previous = data
            try:
                await asyncio.wait_for(changed.wait(), timeout=10)
            except asyncio.TimeoutError:
                pass
    async def read():
        async for _ in ws:
            pass
    tasks = [asyncio.create_task(push()), asyncio.create_task(read())]
    try:
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        request.app["presence_events"].discard(changed)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await ws.close()
    return ws


async def handle_public_config(request: web.Request) -> web.Response:
    """Unauthenticated hints so the login screen can explain itself."""
    ctx: WebUIContext = request.app["ctx"]
    return web.json_response(
        {
            "oauth": ctx.config.oauth_configured,
            "dev_bypass": bool(ctx.config.dev_bypass_user_id),
            "bot": _bot_public(ctx),
        }
    )


async def handle_me(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    user_id = _user_id(payload)
    profile = _profile(payload)
    sessions = resolve_sessions(ctx.bot, user_id, profile)

    # Without the privileged members intent the guild cache is empty, so the
    # permissions needed by the server settings box are fetched over REST once.
    if any(needs_member_fetch(session) for session in sessions):
        await asyncio.gather(
            *(
                ensure_member(ctx.bot, session.guild_id, user_id)
                for session in sessions
                if needs_member_fetch(session)
            ),
            return_exceptions=True,
        )
        sessions = resolve_sessions(ctx.bot, user_id, profile)

    return web.json_response(
        {
            "ok": True,
            "user": {
                "id": str(user_id),
                "name": payload.get("name") or "Listener",
                "avatar": payload.get("avatar") or "",
                "dev": bool(payload.get("dev")),
            },
            "bot": _bot_public(ctx),
            "sessions": [session.public() for session in sessions],
            "connected_channels": connected_channels(ctx.bot),
            "voice_targets": voice_targets_public(ctx.bot, user_id),
            "login": {
                "oauth": ctx.config.oauth_configured,
                "dev_bypass": bool(ctx.config.dev_bypass_user_id),
            },
        }
    )


async def handle_state(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    guild_id = _guild_id(request.query.get("guild_id"))
    session = require_access(ctx, payload, guild_id)
    snapshot = build_snapshot(_guild_state(guild_id), session, started_at=ctx.started_at)
    return web.json_response({"ok": True, "state": snapshot})


def require_search_access(ctx: WebUIContext, payload: dict[str, Any], guild_id: int):
    """Allow lookup before joining, but only from an eligible voice channel."""
    user_id = _user_id(payload)
    shared = resolve_session(ctx.bot, user_id, guild_id, _profile(payload))
    if shared is not None:
        return shared

    allowed = any(
        item["guild_id"] == str(guild_id) and item["can_join"]
        for item in voice_targets_public(ctx.bot, user_id)
    )
    if allowed:
        for guild, channel, member in user_voice_targets(ctx.bot, user_id):
            if guild.id == guild_id:
                # Read-only search needs the guild ID for its cache, not a voice client.
                return VoiceSession(
                    guild_id=guild_id, guild_name=guild.name, guild_icon=None,
                    channel_id=channel.id, channel_name=channel.name,
                    connected=False, member=member,
                )
    return require_access(ctx, payload, guild_id)


async def handle_search(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    guild_id = _guild_id(request.query.get("guild_id"))
    session = require_search_access(ctx, payload, guild_id)
    _check_rate_limit(_user_id(payload), "search")

    query = (request.query.get("q") or "").strip()
    try:
        results = await actions_module.search(ctx, session, query)
    except actions_module.ActionError as exc:
        raise ApiError(exc.status, "search_failed", exc.message) from exc
    return web.json_response({"ok": True, "results": results})


def _metrics_authorised(request: web.Request) -> bool:
    """Optional bearer token: set WEBUI_METRICS_TOKEN to require one."""
    expected = (os.getenv("WEBUI_METRICS_TOKEN") or "").strip()
    if not expected:
        return True
    header = request.headers.get("Authorization", "")
    return hmac.compare_digest(header, f"Bearer {expected}")


async def handle_metrics(request: web.Request) -> web.Response:
    """Prometheus scrape endpoint (aggregate numbers only)."""
    ctx: WebUIContext = request.app["ctx"]
    if not _metrics_authorised(request):
        raise ApiError(401, "unauthorized", "A metrics token is required.")

    guilds: list[dict[str, Any]] = []
    for voice_client in getattr(ctx.bot, "voice_clients", None) or []:
        channel = getattr(voice_client, "channel", None)
        guild = getattr(channel, "guild", None) if channel is not None else None
        if guild is None:
            continue
        guild_id = int(getattr(guild, "id", 0) or 0)
        state = _guild_state(guild_id)
        player = getattr(state, "music_player", None)
        guilds.append(
            {
                "guild_id": str(guild_id),
                "listeners": len(getattr(channel, "members", None) or []),
                "queue": player.queue.qsize() if player is not None else 0,
                "state": snapshot_module.playback_state(player, voice_client),
            }
        )

    samples = metrics.collect(
        bot=ctx.bot,
        ctx=ctx,
        ws_connections=_ws_connections,
        feeding=error_feed.FEED.snapshot(limit=0),
        stats=stats.snapshot(),
        guilds=guilds,
    )
    return web.Response(
        text=metrics.render_prometheus(samples),
        content_type="text/plain",
        charset="utf-8",
    )


async def handle_lyrics(request: web.Request) -> web.Response:
    """Lyrics for the track that is playing, synced when LRCLIB has them."""
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    guild_id = _guild_id(request.query.get("guild_id"))
    session = require_access(ctx, payload, guild_id)
    _check_rate_limit(_user_id(payload), "lyrics")

    player = getattr(_guild_state(guild_id), "music_player", None)
    current = getattr(player, "current_info", None)
    if not current:
        raise ApiError(409, "nothing_playing", "Nothing is playing right now.")

    title, artist = actions_module.track_label(current)
    found = await lyrics_service.lookup(title, artist)
    return web.json_response(
        {
            "ok": True,
            "title": title,
            "artist": artist,
            **found,
        }
    )


async def handle_thumb(request: web.Request) -> web.Response:
    """Proxy artwork so the browser never talks to YouTube/Spotify directly.

    Without this every listener's IP address (and, indirectly, their taste in
    music) is handed to the platform CDNs just to draw a 128 px square.
    """
    ctx: WebUIContext = request.app["ctx"]
    require_session(request, ctx)

    raw = (request.query.get("u") or "").strip()
    target = thumbnails.allowed_url(raw)
    if target is None:
        raise ApiError(400, "bad_thumbnail", "That image is not allowed.")

    data = await thumbnails.fetch(target)
    if data is None:
        raise ApiError(502, "thumbnail_failed", "The artwork could not be loaded.")

    body, content_type = data
    response = web.Response(body=body, content_type=content_type)
    response.headers["Cache-Control"] = "public, max-age=3600"
    return response


async def handle_suggest(request: web.Request) -> web.Response:
    """Fast query completions (no yt-dlp involved, ~50 ms)."""
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    guild_id = _guild_id(request.query.get("guild_id"))
    require_search_access(ctx, payload, guild_id)
    _check_rate_limit(_user_id(payload), "suggest")

    query = (request.query.get("q") or "").strip()
    try:
        suggestions = await actions_module.suggest(query)
    except actions_module.ActionError as exc:
        raise ApiError(exc.status, "suggest_failed", exc.message) from exc
    except Exception:  # suggestions are best effort, never break the UI
        suggestions = []
    return web.json_response({"ok": True, "suggestions": suggestions})


async def handle_diagnostics(request: web.Request) -> web.Response:
    """Everything the access check sees, for when the gate refuses to open."""
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    user_id = _user_id(payload)
    requested = request.query.get("guild_id")

    bot = ctx.bot
    guilds = list(getattr(bot, "guilds", None) or [])

    # The bot's own voice client may be the only source of truth on guilds whose
    # member cache is cold, so keep both views.
    clients: dict[str, Any] = {}
    for voice_client in getattr(bot, "voice_clients", None) or []:
        channel = getattr(voice_client, "channel", None)
        guild = getattr(channel, "guild", None) if channel is not None else None
        if guild is not None:
            clients[str(getattr(guild, "id", ""))] = voice_client

    voice_states: list[dict[str, Any]] = []
    for guild in guilds:
        guild_key = str(getattr(guild, "id", ""))
        states = getattr(guild, "voice_states", None)
        state = states.get(user_id) if isinstance(states, dict) else None
        me = getattr(guild, "me", None)
        me_voice = getattr(getattr(me, "voice", None), "channel", None)
        voice_client = clients.get(guild_key) or getattr(guild, "voice_client", None)
        if me_voice is None and voice_client is not None:
            me_voice = getattr(voice_client, "channel", None)
        if state is None and me_voice is None:
            continue
        channel = getattr(state, "channel", None)
        get_member = getattr(guild, "get_member", None)
        voice_states.append(
            {
                "guild_id": guild_key,
                "guild_name": str(getattr(guild, "name", "")),
                "you_are_in": getattr(channel, "name", None),
                "bot_is_in": getattr(me_voice, "name", None),
                "bot_voice_client_connected": bool(
                    getattr(voice_client, "is_connected", lambda: False)()
                ),
                "member_in_cache": bool(
                    callable(get_member) and get_member(user_id) is not None
                ),
                "voice_state_has_member_object": getattr(state, "member", None) is not None,
            }
        )

    requested_known = False
    if str(requested or "").isdigit():
        requested_known = _known_guild(ctx, int(requested)) is not None

    sessions = resolve_sessions(bot, user_id, _profile(payload))
    return web.json_response(
        {
            "ok": True,
            "requested_guild_id": requested,
            "requested_guild_known": requested_known,
            "you": {"id": str(user_id), "name": payload.get("name") or ""},
            "bot_voice_channels": connected_channels(bot),
            "guild_voice_states": voice_states,
            "sessions": [session.public() for session in sessions],
            "bot_guild_ids": [str(getattr(guild, "id", "")) for guild in guilds][:25],
        }
    )


async def join_user_channel(request, ctx, payload, guild_id):
    """Join only the authenticated listener's current channel, without moving an active bot."""
    user_id = _user_id(payload)
    locks = request.app["join_locks"]
    lock = locks.setdefault(guild_id, asyncio.Lock())
    async with lock:
        target = next((t for t in user_voice_targets(ctx.bot, user_id) if t[0].id == guild_id), None)
        if target is None:
            raise ApiError(403, "not_in_voice", "Join a voice channel in this server first.")
        guild, channel, member = target
        current = resolve_session(ctx.bot, user_id, guild_id, _profile(payload))
        if current and current.connected:
            return current
        occupied = next((c for c in connected_channels(ctx.bot) if c["guild_id"] == str(guild_id)), None)
        if occupied:
            raise ApiError(409, "bot_busy", "Playify is already connected. Join its channel or use Reconnect.")
        if getattr(getattr(channel, "type", None), "name", "") == "stage_voice":
            raise ApiError(409, "stage_not_supported", "Use a regular voice channel for remote joining.")
        permissions_for = getattr(channel, "permissions_for", None)
        me = getattr(guild, "me", None)
        if callable(permissions_for) and me is not None:
            permissions = permissions_for(me)
            if not permissions.connect or not permissions.speak:
                raise ApiError(403, "bot_permissions", "Playify needs Connect and Speak permissions.")
        try:
            vc = await channel.connect(timeout=15.0)
        except Exception as exc:
            logger.warning("Remote voice join failed in guild %s: %s", guild_id, exc)
            raise ApiError(409, "voice_connect_failed", "Could not connect to your voice channel.") from exc
        # The user may move during the Discord connection handshake.
        if not any(g.id == guild_id and c.id == channel.id for g, c, _ in user_voice_targets(ctx.bot, user_id)):
            await vc.disconnect(force=True)
            raise ApiError(403, "voice_changed", "Your voice channel changed during connection.")
        player = _guild_state(guild_id).music_player
        player.voice_client = vc
        session = resolve_session(ctx.bot, user_id, guild_id, _profile(payload))
        if session is None:
            session = VoiceSession(guild_id=guild_id, guild_name=guild.name, guild_icon=None,
                                   channel_id=channel.id, channel_name=channel.name,
                                   member=member, voice_client=vc)
        actions_module._refresh_controller(ctx, guild_id)
        return session


async def handle_action(request: web.Request) -> web.Response:
    ctx: WebUIContext = request.app["ctx"]
    payload = require_session(request, ctx)
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin", "Cross-origin request blocked.")

    body = await read_json(request)
    guild_id = _guild_id(body.get("guild_id"))
    action = str(body.get("action") or "")
    data = body.get("data") if isinstance(body.get("data"), dict) else {}
    _check_rate_limit(_user_id(payload), action)
    if action == "play" and not str(data.get("query") or "").strip():
        raise ApiError(400, "empty_query", "Type a song name or paste a link.")

    try:
        if action in {"join", "play"}:
            session = resolve_session(ctx.bot, _user_id(payload), guild_id, _profile(payload))
            if session is None or action == "join":
                session = await join_user_channel(request, ctx, payload, guild_id)
        else:
            session = require_access(ctx, payload, guild_id)
        if action == "play":
            data = {**data, "voice_user_id": _user_id(payload)}
        result = {"ok": True, "message": "Connected to your voice channel."} if action == "join" else await actions_module.dispatch(ctx, action, data, session)
    except actions_module.ActionError as exc:
        raise ApiError(exc.status, "action_failed", exc.message) from exc
    for event in request.app["presence_events"]:
        event.set()
    return web.json_response(result)


async def handle_websocket(request: web.Request) -> web.WebSocketResponse:
    ctx: WebUIContext = request.app["ctx"]
    if not _is_same_origin(request, ctx):
        raise ApiError(403, "bad_origin", "Cross-origin request blocked.")
    payload = require_session(request, ctx)
    user_id = _user_id(payload)
    guild_id = _guild_id(request.query.get("guild_id"))

    profile = _profile(payload)
    session = resolve_session(ctx.bot, user_id, guild_id, profile)
    if session is None:
        # A refused handshake shows up in the browser as "connection refused";
        # accepting and closing with 4003 plus a reason is far more useful.
        reason, message = access_denial(ctx, user_id, guild_id)
        logger.info("Web UI WebSocket denied (%s) for user %s", reason, user_id)
        denied = web.WebSocketResponse()
        await denied.prepare(request)
        await denied.close(code=4003, message=message.encode()[:120])
        return denied

    ws = web.WebSocketResponse(heartbeat=30.0, max_msg_size=256 * 1024)
    await ws.prepare(request)
    global _ws_connections
    _ws_connections += 1
    send_lock = asyncio.Lock()

    async def send(payload_obj: dict[str, Any]) -> None:
        if ws.closed:
            return
        async with send_lock:
            try:
                await ws.send_json(payload_obj)
            except (ConnectionResetError, RuntimeError):
                pass

    await send(
        {
            "type": "hello",
            "user": {"id": str(user_id), "name": payload.get("name") or "Listener"},
            "guild_id": str(guild_id),
        }
    )

    stop = asyncio.Event()
    changed = asyncio.Event()
    request.app["presence_events"].add(changed)
    last_signature = {"value": ""}

    async def push_state(current_session: Any, *, force: bool = False) -> None:
        snapshot = build_snapshot(
            _guild_state(guild_id), current_session, started_at=ctx.started_at
        )
        signature = json.dumps(
            {k: v for k, v in snapshot.items() if k != "server_time"}, sort_keys=True
        )
        if force or signature != last_signature["value"]:
            last_signature["value"] = signature
            await send({"type": "state", "data": snapshot})

    async def pusher() -> None:
        while not stop.is_set():
            changed.clear()
            if session_from_request(request, ctx) is None:
                await ws.close(code=4001, message=b"Sign in again")
                break
            current = resolve_session(ctx.bot, user_id, guild_id, profile)
            if current is None:
                await send(
                    {
                        "type": "revoked",
                        "message": "You are no longer in Playify's voice channel.",
                    }
                )
                stop.set()
                break
            await push_state(current)
            try:
                await asyncio.wait_for(changed.wait(), timeout=1.0)
            except asyncio.TimeoutError:
                pass

    async def reader() -> None:
        async for message in ws:
            if message.type == WSMsgType.ERROR:
                logger.debug("WebSocket error: %s", ws.exception())
                break
            if message.type == WSMsgType.PING:
                continue
            if message.type != WSMsgType.TEXT:
                continue
            try:
                incoming = json.loads(message.data)
            except (TypeError, ValueError):
                continue
            if not isinstance(incoming, dict):
                continue

            kind = incoming.get("type")
            if kind == "ping":
                await send({"type": "pong", "t": time.time()})
                continue
            if kind != "action":
                continue

            if session_from_request(request, ctx) is None:
                await ws.close(code=4001, message=b"Sign in again")
                break
            request_id = incoming.get("request_id")
            action = str(incoming.get("action") or "")
            data = incoming.get("data") if isinstance(incoming.get("data"), dict) else {}

            current = resolve_session(ctx.bot, user_id, guild_id, profile)
            if current is None:
                await send(
                    {
                        "type": "result",
                        "request_id": request_id,
                        "ok": False,
                        "message": "You are no longer in Playify's voice channel.",
                    }
                )
                stop.set()
                break
            try:
                _check_rate_limit(user_id, action)
                if action == "play":
                    data = {**data, "voice_user_id": user_id}
                result = await actions_module.dispatch(ctx, action, data, current)
                await send(
                    {
                        "type": "result",
                        "request_id": request_id,
                        "ok": True,
                        "message": result.get("message") or "",
                        "notices": result.get("notices") or [],
                    }
                )
            except actions_module.ActionError as exc:
                await send(
                    {
                        "type": "result",
                        "request_id": request_id,
                        "ok": False,
                        "message": exc.message,
                    }
                )
            except ApiError as exc:
                await send(
                    {
                        "type": "result",
                        "request_id": request_id,
                        "ok": False,
                        "message": exc.message,
                    }
                )
            except Exception:  # pragma: no cover - safety net
                logger.exception("WebSocket action '%s' failed", action)
                await send(
                    {
                        "type": "result",
                        "request_id": request_id,
                        "ok": False,
                        "message": "That action failed. Check the bot logs.",
                    }
                )
            await push_state(current, force=True)

    tasks = [asyncio.create_task(pusher()), asyncio.create_task(reader())]
    try:
        await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
    finally:
        request.app["presence_events"].discard(changed)
        _ws_connections = max(0, _ws_connections - 1)
        stop.set()
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        if not ws.closed:
            await ws.close()
    return ws


# ---------------------------------------------------------------------------
# Application factory
# ---------------------------------------------------------------------------


def create_app(ctx: WebUIContext) -> web.Application:
    app = web.Application(middlewares=[error_middleware, hardening_middleware])
    app["ctx"] = ctx
    app["devices"] = Devices(ctx.config.device_store)
    app["presence_events"] = set()
    app["join_locks"] = {}
    async def voice_changed(member, before, after):
        if getattr(before, "channel", None) != getattr(after, "channel", None):
            for event in app["presence_events"]:
                event.set()
    async def startup(app):
        await app["devices"].load()
        register = getattr(ctx.bot, "add_listener", None)
        if callable(register):
            register(voice_changed, "on_voice_state_update")
    app.on_startup.append(startup)

    app.router.add_get("/", handle_index)
    app.router.add_get("/healthz", handle_health)
    app.router.add_get("/auth/login", handle_login)
    app.router.add_get("/auth/callback", handle_callback)
    app.router.add_post("/auth/logout", handle_logout)

    app.router.add_get("/api/config", handle_public_config)
    app.router.add_get("/api/me", handle_me)
    app.router.add_get("/api/state", handle_state)
    app.router.add_get("/api/search", handle_search)
    app.router.add_get("/api/suggest", handle_suggest)
    app.router.add_get("/api/lyrics", handle_lyrics)
    app.router.add_get("/metrics", handle_metrics)
    app.router.add_get("/thumb", handle_thumb)
    app.router.add_get("/api/diagnostics", handle_diagnostics)
    app.router.add_post("/api/action", handle_action)
    app.router.add_get("/ws", handle_websocket)
    app.router.add_get("/ws/presence", handle_presence)
    app.router.add_post("/api/device/link", handle_device_link)
    app.router.add_post("/api/device/redeem", handle_device_redeem)
    app.router.add_post("/api/device/revoke", handle_device_revoke)
    async def handle_deck(request):
        return web.FileResponse(STATIC_DIR / "deck.html", headers={"Cache-Control": "no-cache", "Content-Security-Policy": CSP})
    app.router.add_get("/deck", handle_deck)

    async def handle_favicon(_request: web.Request) -> web.Response:
        return web.FileResponse(STATIC_DIR / "favicon.svg")

    app.router.add_get("/favicon.ico", handle_favicon)

    async def handle_manifest(_request: web.Request) -> web.Response:
        return web.FileResponse(
            STATIC_DIR / "manifest.webmanifest",
            headers={"Content-Type": "application/manifest+json"},
        )

    async def handle_service_worker(_request: web.Request) -> web.Response:
        # The worker must stay at the origin root to control the whole panel.
        return web.FileResponse(
            STATIC_DIR / "sw.js",
            headers={
                "Content-Type": "text/javascript",
                "Service-Worker-Allowed": "/",
                "Cache-Control": "no-cache",
            },
        )

    app.router.add_get("/manifest.webmanifest", handle_manifest)
    app.router.add_get("/sw.js", handle_service_worker)
    app.router.add_static("/static/", STATIC_DIR, show_index=False, append_version=False)

    async def _cleanup(app: web.Application) -> None:
        unregister = getattr(ctx.bot, "remove_listener", None)
        if callable(unregister):
            unregister(voice_changed, "on_voice_state_update")
        await ctx.oauth.close()

    app.on_cleanup.append(_cleanup)
    return app
