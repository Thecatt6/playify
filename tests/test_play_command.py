import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from yt_dlp.utils import DownloadError

from src.playify.commands import music
from src.playify.services import voice


@pytest.fixture
def play_request(monkeypatch):
    player = SimpleNamespace(
        queue=asyncio.Queue(),
        current_info={"title": "Already playing"},
        voice_client=Mock(),
        last_error=None,
    )
    player.voice_client.is_playing.return_value = True
    state = SimpleNamespace(locale=music.Locale.EN_US, music_player=player)
    interaction = SimpleNamespace(
        guild=SimpleNamespace(id=42),
        user=object(),
        response=SimpleNamespace(is_done=lambda: True),
        followup=SimpleNamespace(send=AsyncMock()),
    )
    monkeypatch.setattr(music, "get_guild_state", lambda guild_id: state)
    monkeypatch.setattr(music, "IS_PUBLIC_VERSION", False)
    monkeypatch.setattr(music, "get_request_voice_channel", AsyncMock(return_value=object()))
    monkeypatch.setattr(music, "ensure_voice_connection", AsyncMock(return_value=player.voice_client))
    monkeypatch.setattr(music, "handle_playback_error", AsyncMock())
    monkeypatch.setattr(music, "update_controller", AsyncMock())
    return interaction, player


@pytest.mark.parametrize("query", ["FADED", "https://www.youtube.com/watch?v=qdpXxGPqW-Y"])
@pytest.mark.asyncio
async def test_unavailable_format_keeps_existing_playback(play_request, monkeypatch, query):
    interaction, player = play_request
    queued = {"title": "Next track"}
    await player.queue.put(queued)
    current = player.current_info
    extract = AsyncMock(side_effect=DownloadError("Requested format is not available"))
    monkeypatch.setattr(music, "fetch_video_info_with_retry", extract)

    await music.play.callback(interaction, query)

    assert player.current_info is current
    assert player.queue.get_nowait() is queued
    music.ensure_voice_connection.assert_not_awaited()
    music.handle_playback_error.assert_not_awaited()
    response = interaction.followup.send.await_args.kwargs
    assert response["ephemeral"]
    assert "playable audio format" in response["embed"].description


@pytest.mark.asyncio
async def test_empty_search_does_not_connect(play_request, monkeypatch):
    interaction, player = play_request
    monkeypatch.setattr(music, "fetch_video_info_with_retry", AsyncMock(return_value={"entries": []}))

    await music.play.callback(interaction, "FADED")

    assert player.queue.empty()
    music.ensure_voice_connection.assert_not_awaited()
    music.handle_playback_error.assert_not_awaited()
    interaction.followup.send.assert_awaited_once()


@pytest.mark.asyncio
async def test_successful_search_connects_and_enqueues(play_request, monkeypatch):
    interaction, player = play_request
    video_url = "https://www.youtube.com/watch?v=qdpXxGPqW-Y"
    extract = AsyncMock(return_value={"entries": [{"title": "FADED", "webpage_url": video_url}]})
    monkeypatch.setattr(music, "fetch_video_info_with_retry", extract)

    await music.play.callback(interaction, "FADED")

    extract.assert_awaited_once_with("ytsearch:FADED", ydl_opts_override={"noplaylist": True})
    music.ensure_voice_connection.assert_awaited_once_with(interaction)
    assert player.queue.get_nowait()["url"] == video_url
    interaction.followup.send.assert_not_awaited()


@pytest.mark.asyncio
async def test_youtube_extraction_uses_default_clients(monkeypatch):
    extract = AsyncMock(return_value={"title": "FADED"})
    monkeypatch.setattr(voice, "url_cache", {})
    monkeypatch.setattr(voice, "run_ydl_with_low_priority", extract)

    await voice.fetch_video_info_with_retry("ytsearch:FADED")

    opts, query = extract.await_args.args
    assert query == "ytsearch:FADED"
    assert "extractor_args" not in opts
