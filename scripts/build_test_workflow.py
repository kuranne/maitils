"""Dynamic build/test workflow orchestrating Maitils tasks via `run --json` (run-cli)."""

import asyncio
import json
import os

WORKSPACE = WORKSPACES[0] if WORKSPACES else "/Users/kuranne/Projects/github/kuranne/utils"


def build_env():
    """Returns a child environment with ANSI colors disabled for clean JSON parsing."""
    env = os.environ.copy()
    env["NO_COLOR"] = "1"
    return env


def required_tasks_for_mode(mode):
    """Returns the ordered task groups for the selected workflow mode."""
    if mode == "test":
        return (["test-rust", "lint-macos"], "build-rust", ["test-macos"])
    if mode == "build":
        return ([], "build-rust", ["build-macos", "verify-app"])
    return (["test-rust", "lint-macos"], "build-rust", ["test-macos", "build-macos", "verify-app"])


async def run_cli_json(cli_args, label):
    """Runs `run <cli_args> --json --no-color --plain` and returns the parsed JSON report."""
    cmd = ["run", *cli_args, "--json", "--no-color", "--plain"]
    proc = await asyncio.create_subprocess_exec(
        *cmd,
        cwd=WORKSPACE,
        env=build_env(),
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.PIPE,
    )
    stdout_bytes, stderr_bytes = await proc.communicate()
    stdout_text = stdout_bytes.decode("utf-8", errors="replace").strip()
    stderr_text = stderr_bytes.decode("utf-8", errors="replace").strip()

    if not stdout_text:
        return {
            "task": label,
            "ok": False,
            "exit_code": proc.returncode if proc.returncode is not None else -1,
            "duration_secs": 0.0,
            "peak_memory_bytes": 0,
            "summary": stderr_text or "Empty output from run CLI",
        }

    try:
        report = json.loads(stdout_text)
    except json.JSONDecodeError as exc:
        return {
            "task": label,
            "ok": False,
            "exit_code": proc.returncode if proc.returncode is not None else -1,
            "duration_secs": 0.0,
            "peak_memory_bytes": 0,
            "summary": f"Invalid JSON from run CLI ({exc}): {stdout_text[:200]}",
        }

    run_info = report.get("run") or {}
    errors = report.get("errors") or []
    stages = report.get("stages") or []

    # Support `run` 1.2.0+ task DAG JSON (`stages`) alongside legacy `run` reports (`--list`).
    target_stage = None
    if stages:
        for stage in stages:
            if stage.get("name") == label:
                target_stage = stage
                break
        if target_stage is None:
            target_stage = stages[-1]

    if target_stage is not None:
        duration_secs = float(target_stage.get("duration_secs") or 0.0)
        peak_memory_bytes = int(target_stage.get("peak_memory_bytes") or 0)
        if target_stage.get("skipped"):
            summary = f"skipped ({target_stage.get('skip_reason') or 'up_to_date'})"
        else:
            stage_run = {
                "stdout": target_stage.get("stdout") or "",
                "stderr": target_stage.get("stderr") or "",
            }
            stage_errors = [target_stage["error"]] if target_stage.get("error") else errors
            summary = (
                summarize_report(report, stage_run, stage_errors, stderr_text)
                if not target_stage.get("ok", False)
                else str(target_stage.get("summary") or summarize_report(report, stage_run, stage_errors, stderr_text))[:200]
            )
    else:
        duration_secs = float(run_info.get("duration_secs") or 0.0)
        peak_memory_bytes = int(run_info.get("peak_memory_bytes") or 0)
        summary = summarize_report(report, run_info, errors, stderr_text)

    return {
        "task": label,
        "ok": bool(report.get("ok", False)),
        "exit_code": int(report.get("exit_code", proc.returncode or 0)),
        "duration_secs": duration_secs,
        "peak_memory_bytes": peak_memory_bytes,
        "summary": summary,
        "raw": report,
    }


def summarize_report(report, run_info, errors, stderr_text):
    """Builds a concise one-line status summary from a `run --json` report."""
    if not report.get("ok", False):
        if errors:
            first = errors[0]
            if isinstance(first, dict):
                return str(first.get("message") or first)[:200]
            return str(first)[:200]
        err_out = (run_info.get("stderr") or stderr_text or "").strip().splitlines()
        return err_out[-1][:200] if err_out else "Task failed"

    out_lines = [
        line.strip()
        for line in (run_info.get("stdout") or "").splitlines()
        if line.strip()
    ]
    err_lines = [
        line.strip()
        for line in (run_info.get("stderr") or "").splitlines()
        if line.strip()
    ]
    for line in err_lines + out_lines:
        if "test result:" in line and "0 passed; 0 failed" not in line:
            return line[:200]
    for line in reversed(err_lines + out_lines):
        if any(token in line for token in ("Executed ", "Built ", "Finished ", "CODESIGN", "OK")):
            return line[:200]
    if out_lines:
        return out_lines[-1][:200]
    if err_lines:
        return err_lines[-1][:200]
    return "OK"


async def run_declared_task(task_name):
    """Executes one declared Run.toml task through `run --task <name> --json`."""
    return await run_cli_json(["--task", task_name], task_name)


async def execute_workflow():
    """Discovers Run.toml tasks, runs parallel/staged phases, and prints a summary."""
    mode = str(args.get("mode", "check")).lower()
    if mode not in {"check", "test", "build"}:
        raise ValueError(f"Unsupported mode '{mode}'. Use 'check', 'test', or 'build'.")

    parallel_tasks, rust_build_task, macos_pipeline = required_tasks_for_mode(mode)
    needed = set(parallel_tasks) | {rust_build_task} | set(macos_pipeline)

    phase("Discover")
    listed = await run_cli_json(["--list"], "list-tasks")
    if not listed["ok"]:
        raise RuntimeError(f"run --list failed: {listed['summary']}")
    task_stdout = ((listed.get("raw") or {}).get("run") or {}).get("stdout") or ""
    declared = [line.strip() for line in task_stdout.splitlines() if line.strip()]
    missing = sorted(needed - set(declared))
    if missing:
        raise RuntimeError(f"Missing required Run.toml tasks: {missing}")
    log(f"Mode={mode} | Found {len(declared)} tasks: {', '.join(declared)}")

    results = []

    if parallel_tasks:
        phase("Rust & Lint (Parallel)")
        batch = await asyncio.gather(*(run_declared_task(name) for name in parallel_tasks))
        results.extend(batch)
        for item in batch:
            log(f"{'PASS' if item['ok'] else 'FAIL'} {item['task']} ({item['duration_secs']:.2f}s) - {item['summary']}")
        if any(not item["ok"] for item in batch):
            raise RuntimeError("Parallel Rust/lint phase failed; stopping before downstream stages.")

    phase("Build Rust Core")
    rust_res = await run_declared_task(rust_build_task)
    results.append(rust_res)
    log(f"{'PASS' if rust_res['ok'] else 'FAIL'} {rust_res['task']} ({rust_res['duration_secs']:.2f}s) - {rust_res['summary']}")
    if not rust_res["ok"]:
        raise RuntimeError(f"{rust_build_task} failed: {rust_res['summary']}")

    phase("macOS Pipeline")
    for task_name in macos_pipeline:
        item = await run_declared_task(task_name)
        results.append(item)
        log(f"{'PASS' if item['ok'] else 'FAIL'} {item['task']} ({item['duration_secs']:.2f}s) - {item['summary']}")
        if not item["ok"]:
            break

    phase("Summary")
    failures = []
    for item in results:
        status = "PASS" if item["ok"] else "FAIL"
        mem_mb = item["peak_memory_bytes"] / (1024 * 1024)
        log(f"[{status}] {item['task']}: exit={item['exit_code']} time={item['duration_secs']:.2f}s mem={mem_mb:.1f}MB | {item['summary']}")
        if not item["ok"]:
            failures.append(item["task"])

    if failures:
        raise RuntimeError(f"Workflow failed on task(s): {', '.join(failures)}")
    return [
        {k: v for k, v in item.items() if k != "raw"}
        for item in results
    ]


summary_results = await execute_workflow()
summary_results
