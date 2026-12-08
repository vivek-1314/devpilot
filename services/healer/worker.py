import asyncio
import logging
import traceback

from fastapi.concurrency import run_in_threadpool

from services.common.db import get_db
from services.healer import report

log = logging.getLogger(__name__)

TASK = "heal_ci_failure"
POLL_SECONDS = 5


def _update(run_id: str, **fields):
    get_db().table("agent_runs").update(fields).eq("id", run_id).execute()


def _claim() -> dict | None:
    db = get_db()
    rows = (
        db.table("agent_runs").select("*")
        .eq("task", TASK).eq("status", "queued")
        .order("created_at").limit(1).execute().data
    )
    if not rows:
        return None
    run = rows[0]
    won = (
        db.table("agent_runs")
        .update({"status": "running", "stage": "building_report"})
        .eq("id", run["id"]).eq("status", "queued")
        .execute().data
    )
    return run if won else None


async def _process(run: dict):
    try:
        incident = await report.build(run)
        if incident is None:
            await run_in_threadpool(
                _update, run["id"], status="skipped", stage="report", error="no failed job found"
            )
            return
        await run_in_threadpool(_update, run["id"], stage="reported", report=incident)
    except Exception:
        log.exception("run %s failed", run["id"])
        await run_in_threadpool(
            _update, run["id"], status="failed", error=traceback.format_exc()[-2000:]
        )


async def run_forever():
    while True:
        try:
            run = await run_in_threadpool(_claim)
            if run:
                await _process(run)
                continue
        except Exception:
            log.exception("worker loop error")
        await asyncio.sleep(POLL_SECONDS)