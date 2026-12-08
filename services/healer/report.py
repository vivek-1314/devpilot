import re

import yaml
from fastapi.concurrency import run_in_threadpool

from services.common.db import get_db
from services.common.github import get_installation_token
from services.healer import github

_TS = re.compile(r"^\d{4}-\d{2}-\d{2}T[\d:.]+Z ?", re.M)


def _repo(repo_id: int) -> dict | None:
    rows = (
        get_db().table("repositories")
        .select("id,installation_id,full_name,default_branch")
        .eq("id", repo_id).limit(1).execute().data
    )
    return rows[0] if rows else None


def _excerpt(log: str, before: int = 60, after: int = 15, cap: int = 6000) -> str:
    lines = _TS.sub("", log).splitlines()
    idx = next((i for i, l in enumerate(lines) if "##[error]" in l), max(len(lines) - after, 0))
    return "\n".join(lines[max(idx - before, 0) : idx + after])[-cap:]


def _command(workflow_yaml: str, job_name: str, step_name: str | None) -> str | None:
    if not step_name:
        return None
    try:
        jobs = (yaml.safe_load(workflow_yaml) or {}).get("jobs", {})
    except yaml.YAMLError:
        return None
    for key, job in jobs.items():
        name = job.get("name", key)
        if job_name == name or job_name == key or job_name.startswith(str(name)):
            for step in job.get("steps", []):
                if step.get("name") == step_name:
                    return step.get("run")
    return None


async def build(run: dict) -> dict | None:
    repo = await run_in_threadpool(_repo, run["repo_id"])
    if repo is None:
        raise RuntimeError("repository not found")

    full_name = repo["full_name"]
    token = await get_installation_token(repo["installation_id"])

    jobs = await github.failed_jobs(token, full_name, run["workflow_run_id"])
    if not jobs:
        return None
    job = jobs[0]
    step = job["failed_steps"][0] if job["failed_steps"] else None

    log = await github.job_log(token, full_name, job["id"])
    wf = await github.workflow_file(token, full_name, run["workflow_run_id"], run["head_sha"])
    commit = await github.commit_files(token, full_name, run["head_sha"])

    return {
        "repo": full_name,
        "branch": run["head_branch"],
        "sha": run["head_sha"],
        "workflow": wf["path"],
        "job": job["name"],
        "failed_step": step,
        "command": _command(wf["content"], job["name"], step),
        "log_excerpt": _excerpt(log),
        "commit": commit,
    }