import yaml

RUNNERS = {"ubuntu-24.04", "windows-2025"}
GUARDED_RUNNERS = {
    "${{ github.actor == 'serviroo' && (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository) && 'boat' || 'ubuntu-24.04' }}",
    "${{ github.event_name == 'workflow_dispatch' && 'depot-windows-2025-4' || 'windows-2025' }}",
}
SAFE_GUARDED_TRIGGERS = {"push", "pull_request", "workflow_dispatch", "merge_group", "schedule"}
ALLOWED = "use exactly ubuntu-24.04, windows-2025, an allowlisted fork-guarded runner expression, or windows-2022 for the baseline cleanup-refs job"
PINNED = (".github/workflows/baseline.yml", "cleanup-refs")
STRING = "tag:yaml.org,2002:str"


def entries(node):
    if not isinstance(node, yaml.MappingNode):
        return None
    names = [key.value for key, _ in node.value if isinstance(key, yaml.ScalarNode) and key.tag == STRING]
    if len(names) < len(node.value) or len(set(names)) < len(names):
        return None
    return {key.value: (key, value) for key, value in node.value}


def triggers(node):
    if isinstance(node, yaml.ScalarNode) and node.tag == STRING:
        return None if node.value == "schedule" else {node.value}
    if isinstance(node, yaml.SequenceNode):
        if all(isinstance(item, yaml.ScalarNode) and item.tag == STRING for item in node.value):
            names = {item.value for item in node.value}
            return None if "schedule" in names else names
        return None
    mapping = entries(node)
    if mapping is None:
        return None
    for event, (_, value) in mapping.items():
        if event == "schedule":
            if not isinstance(value, yaml.SequenceNode) or not value.value:
                return None
            for item in value.value:
                item_entries = entries(item)
                if item_entries is None or "cron" not in item_entries:
                    return None
                _, cron_node = item_entries["cron"]
                if not isinstance(cron_node, yaml.ScalarNode) or cron_node.tag != STRING or not cron_node.value.strip():
                    return None
            continue
        if isinstance(value, yaml.ScalarNode) and value.style is None and value.value in {"", "null", "Null", "NULL", "~"}:
            continue
        if entries(value) is None:
            return None
    return set(mapping)


def check(root):
    failures = []
    for path in sorted((root / ".github/workflows").glob("*.y*ml")):
        relative = path.relative_to(root).as_posix()
        text = path.read_text(encoding="utf-8-sig")
        try:
            document = yaml.compose(text, Loader=yaml.BaseLoader)
        except yaml.YAMLError as error:
            mark = getattr(error, "problem_mark", None)
            failures.append(f"{relative}:{mark.line + 1 if mark else 1}: cannot be read as YAML; {ALLOWED}")
            continue
        workflow = entries(document)
        if workflow is None or "jobs" not in workflow:
            failures.append(f"{relative}:1: has no jobs mapping with unique plain names; {ALLOWED}")
            continue
        workflow_triggers = triggers(workflow["on"][1]) if "on" in workflow else None
        jobs_key, jobs_node = workflow["jobs"]
        jobs = entries(jobs_node)
        if jobs is None:
            failures.append(f"{relative}:{jobs_key.start_mark.line + 1}: jobs are not unique plain names; {ALLOWED}")
            continue
        for name, (job_key, job_node) in jobs.items():
            job = entries(job_node)
            where = f"{relative}:{job_key.start_mark.line + 1}: job {name}"
            if job is None:
                failures.append(f"{where} is not a mapping with unique plain names; {ALLOWED}")
                continue
            if "runs-on" not in job:
                failures.append(f"{where} has no runs-on; {ALLOWED}")
                continue
            runs_on_key, runs_on = job["runs-on"]
            if isinstance(runs_on, yaml.ScalarNode) and runs_on.tag == STRING:
                if runs_on.value in RUNNERS:
                    continue
                if (relative, name) == PINNED and runs_on.value == "windows-2022":
                    continue
                if runs_on.value in GUARDED_RUNNERS:
                    if workflow_triggers and workflow_triggers.issubset(SAFE_GUARDED_TRIGGERS):
                        continue
                    failures.append(
                        f"{relative}:{runs_on_key.start_mark.line + 1}: job {name} uses guarded runner with unsafe or unreadable triggers; "
                        f"guarded runners require triggers in {sorted(SAFE_GUARDED_TRIGGERS)}"
                    )
                    continue
            value = " ".join(text[runs_on.start_mark.index:runs_on.end_mark.index].split())
            failures.append(f"{relative}:{runs_on_key.start_mark.line + 1}: job {name} runs on {value}; {ALLOWED}")
    return failures
