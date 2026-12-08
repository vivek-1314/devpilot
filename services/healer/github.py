import httpx

API = "https://api.github.com"


def _headers(token: str) -> dict:
    return {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    }


async def failed_jobs(token: str, full_name: str, run_id: int) -> list[dict]:
    async with httpx.AsyncClient(timeout=30) as client:
        r = await client.get(
            f"{API}/repos/{full_name}/actions/runs/{run_id}/jobs",
            headers=_headers(token),
            params={"per_page": 100},
        )
        r.raise_for_status()

    out = []
    for job in r.json()["jobs"]:
        if job.get("conclusion") != "failure":
            continue
        steps = [s["name"] for s in job.get("steps", []) if s.get("conclusion") == "failure"]
        out.append({"id": job["id"], "name": job["name"], "failed_steps": steps})
    return out


async def job_log(token: str, full_name: str, job_id: int) -> str:
    async with httpx.AsyncClient(timeout=60, follow_redirects=True) as client:
        r = await client.get(
            f"{API}/repos/{full_name}/actions/jobs/{job_id}/logs",
            headers=_headers(token),
        )
        r.raise_for_status()
        return r.text


async def workflow_file(token: str, full_name: str, run_id: int, ref: str) -> dict:
    async with httpx.AsyncClient(timeout=30) as client:
        r = await client.get(
            f"{API}/repos/{full_name}/actions/runs/{run_id}",
            headers=_headers(token),
        )
        r.raise_for_status()
        path = r.json()["path"]

        r = await client.get(
            f"{API}/repos/{full_name}/contents/{path}",
            headers={**_headers(token), "Accept": "application/vnd.github.raw+json"},
            params={"ref": ref},
        )
        r.raise_for_status()
        return {"path": path, "content": r.text}


async def commit_files(token: str, full_name: str, sha: str, max_patch: int = 3000) -> dict:
    async with httpx.AsyncClient(timeout=30) as client:
        r = await client.get(
            f"{API}/repos/{full_name}/commits/{sha}",
            headers=_headers(token),
        )
        r.raise_for_status()

    data = r.json()
    files = [
        {
            "path": f["filename"],
            "status": f["status"],
            "additions": f["additions"],
            "deletions": f["deletions"],
            "patch": (f.get("patch") or "")[:max_patch],
        }
        for f in data.get("files", [])
    ]
    return {
        "message": data["commit"]["message"],
        "author": data["commit"]["author"]["name"],
        "files": files,
    }