"""Healer service (internal). No user checks here: the api service checks the
repository, ownership and enabled status BEFORE forwarding the request.

  POST /healer/runs             queue a CI-failure run (called by api webhook)
  GET  /healer/runs/{run_id}    status, stage and report of one run
"""
import logging

from fastapi import APIRouter, HTTPException
from fastapi.concurrency import run_in_threadpool
from pydantic import BaseModel

from services.common.db import get_db

log = logging.getLogger(__name__)

router = APIRouter(prefix="/healer", tags=["healer"])

TASK = "heal_ci_failure"


class RunBody(BaseModel):
    repo_id: int
    workflow_run_id: int
    head_sha: str
    head_branch: str


def _queue(body: RunBody) -> dict:
    if body.head_branch.startswith("devpilot/"):
        return {"queued": False, "reason": "own_branch"}

    db = get_db()
    try:
        row = (
            db.table("agent_runs")
            .insert(
                {
                    "repo_id": body.repo_id,
                    "task": TASK,
                    "workflow_run_id": body.workflow_run_id,
                    "head_sha": body.head_sha,
                    "head_branch": body.head_branch,
                    "stage": "queued",
                }
            )
            .execute()
            .data[0]
        )
        return {"queued": True, "id": row["id"]}
    except Exception:
        existing = (
            db.table("agent_runs").select("id")
            .eq("task", TASK).eq("workflow_run_id", body.workflow_run_id)
            .limit(1).execute().data
        )
        if existing:
            return {"queued": False, "reason": "duplicate", "id": existing[0]["id"]}
        log.exception("could not queue run for repo %s", body.repo_id)
        raise


def _get(run_id: str) -> dict | None:
    rows = (
        get_db().table("agent_runs")
        .select("id,repo_id,status,stage,report,error,created_at,updated_at")
        .eq("id", run_id).limit(1).execute().data
    )
    return rows[0] if rows else None


@router.post("/runs", status_code=202)
async def queue_run(body: RunBody):
    return await run_in_threadpool(_queue, body)


@router.get("/runs/{run_id}")
async def get_run(run_id: str):
    run = await run_in_threadpool(_get, run_id)
    if run is None:
        raise HTTPException(404, "Run not found.")
    return run