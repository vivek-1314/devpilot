import asyncio
from contextlib import asynccontextmanager

from fastapi import FastAPI
from services.healer.router import router
from services.healer.worker import run_forever


@asynccontextmanager
async def lifespan(app: FastAPI):
    task = asyncio.create_task(run_forever())
    yield
    task.cancel()


app = FastAPI(title="healer", lifespan=lifespan)
app.include_router(router)


@app.get("/health")
def health():
    return {"ok": True}