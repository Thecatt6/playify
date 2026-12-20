"""Persistent and revocable companion device sessions."""
import asyncio
import hashlib
import json
import os
import secrets
import time

class Devices:
    def __init__(self, path):
        self.path = path
        self.links = {}
        self.tokens = {}
        self.lock = asyncio.Lock()

    @staticmethod
    def digest(token):
        return hashlib.sha256(token.encode()).hexdigest()

    async def load(self):
        if self.path and self.path.exists():
            self.tokens = await asyncio.to_thread(lambda: json.loads(self.path.read_text()))

    async def save(self):
        if not self.path:
            return
        data = json.dumps(self.tokens)
        def write():
            self.path.parent.mkdir(parents=True, exist_ok=True)
            temp = self.path.with_suffix(".tmp")
            fd = os.open(temp, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(data)
            os.replace(temp, self.path)
        await asyncio.to_thread(write)

    def issue(self, profile):
        now = time.time()
        self.links = {k:v for k,v in self.links.items() if v[0] > now}
        if len(self.links) >= 1024:
            raise ValueError("Too many pending links")
        code = secrets.token_urlsafe(24)
        self.links[self.digest(code)] = (now + 300, {k:profile[k] for k in ("sub","name","username","avatar") if k in profile})
        return code

    async def redeem(self, code):
        async with self.lock:
            link = self.links.pop(self.digest(code), None)
            if not link or link[0] <= time.time():
                return None
            token = secrets.token_urlsafe(48)
            key = self.digest(token)
            self.tokens[key] = link[1]
            try:
                await self.save()
            except Exception:
                self.tokens.pop(key, None)
                raise
            return token

    def authenticate(self, token):
        return self.tokens.get(self.digest(token)) if token and len(token) <= 256 else None

    async def revoke(self, token=None, user=None):
        async with self.lock:
            previous = self.tokens.copy()
            if token:
                self.tokens.pop(self.digest(token), None)
            else:
                self.tokens = {k:v for k,v in self.tokens.items() if v["sub"] != user}
                self.links = {k:v for k,v in self.links.items() if v[1]["sub"] != user}
            try:
                await self.save()
            except Exception:
                self.tokens = previous
                raise
