#!/usr/bin/env python3
"""Checkpoint explicitly registered Compose projects using local named volumes."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

HELPER = "alpine:3.23"
NAME = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*")
PROJECT = re.compile(r"[a-z0-9][a-z0-9_-]*")
STATE = ".devbox-docker-state"
REGISTRY = ".config/devbox/docker-projects.tsv"

def docker(*args, capture=False, stdin=None, stdout=None):
    return subprocess.run(["docker", *args], check=True, stdin=stdin,
                          stdout=subprocess.PIPE if capture else stdout,
                          text=capture).stdout

def json_docker(*args):
    return json.loads(docker(*args, capture=True))

def inside(root, relative):
    path = (root / relative).resolve()
    if not path.is_relative_to(root) or path == root:
        raise ValueError("Project path must be inside persistent root")
    return path

def registry(root):
    path = root / REGISTRY
    if not path.exists():
        return {}
    if path.is_symlink():
        raise ValueError("Registry cannot be a symlink")
    result = {}
    for line in path.read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        project, relative = line.split("\t")
        if not PROJECT.fullmatch(project) or project in result:
            raise ValueError("Invalid or duplicate Compose project")
        if Path(relative).is_absolute() or not inside(root, relative).is_file():
            raise ValueError("Compose file must be a relative existing file")
        result[project] = relative
    return result

def compose(root, project, relative, *args, **kwargs):
    return docker("compose", "-p", project, "-f", str(inside(root, relative)), *args, **kwargs)

def configuration(root, project, relative):
    cfg = json.loads(compose(root, project, relative, "config", "--format", "json", capture=True))
    volumes = {}
    for key, value in cfg.get("volumes", {}).items():
        value = value or {}
        if value.get("external") or value.get("driver") not in (None, "local") or value.get("driver_opts"):
            raise ValueError("External or non-local volume not supported")
        name = value.get("name", project + "_" + key)
        if not NAME.fullmatch(name):
            raise ValueError("Invalid volume name")
        volumes[key] = name
    for network in cfg.get("networks", {}).values():
        if network and network.get("external"):
            raise ValueError("External network not supported")
    for svc in cfg.get("services", {}).values():
        if any(svc.get(k) for k in ("privileged", "devices", "device_cgroup_rules",
                                    "cap_add", "security_opt", "volumes_from", "use_api_socket",
                                    "configs", "secrets", "develop", "hooks", "post_start", "pre_stop")):
            raise ValueError("Project uses unsupported host access or external resources")
        if any(svc.get(k) == "host" for k in ("network_mode", "pid", "ipc", "uts")):
            raise ValueError("Host namespace not supported")
        for mount in svc.get("volumes", []):
            if mount.get("type") == "volume" and mount.get("source") in volumes:
                continue
            if mount.get("type") == "bind":
                source = Path(mount["source"]).resolve()
                if source.is_relative_to(root) and source != root and not source.is_relative_to(root / STATE):
                    continue
            if mount.get("type") == "tmpfs":
                continue
            raise ValueError("Only declared local volumes and in-root bind mounts are supported")
    return cfg, sorted(set(volumes.values()))

def containers(project):
    ids = docker("ps", "-aq", "--filter", "label=com.docker.compose.project=" + project, capture=True).split()
    return json_docker("inspect", *ids) if ids else []

def volume_check(project, name, existing):
    if name not in existing:
        raise ValueError("Declared volume does not exist: " + name)
    info = json_docker("volume", "inspect", name)[0]
    if info.get("Driver") != "local" or info.get("Options") or (info.get("Labels") or {}).get("com.docker.compose.project") != project:
        raise ValueError("Volume is not owned by this Compose project")
    users = docker("ps", "-aq", "--filter", "volume=" + name, capture=True).split()
    if users:
        for item in json_docker("inspect", *users):
            if item["Config"]["Labels"].get("com.docker.compose.project") != project:
                raise ValueError("Volume shared with another project")

def ensure_helper():
    if subprocess.run(["docker", "image", "inspect", HELPER], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode:
        docker("pull", HELPER, stdout=subprocess.DEVNULL)

def helper(name, read_only, *args, **kwargs):
    mount = "type=volume,source=" + name + ",target=/data,volume-nocopy"
    if read_only:
        mount += ",readonly"
    docker("run", "--rm", "-i", "--network", "none", "--read-only",
           "--mount", mount, HELPER, "tar", *args, **kwargs)

def save(root):
    projects = registry(root)
    target = root / STATE
    if not projects:
        if target.exists():
            raise ValueError("Docker registry is empty but prior checkpoint exists; review before removing it")
        return
    docker("info", capture=True)
    ensure_helper()
    existing = set(docker("volume", "ls", "-q", capture=True).split())
    plans = []
    for project, relative in projects.items():
        cfg, volumes = configuration(root, project, relative)
        items = containers(project)
        running, services, images = [], set(), set()
        for item in items:
            labels = item["Config"]["Labels"]
            service = labels.get("com.docker.compose.service")
            if service not in cfg["services"] or labels.get("com.docker.compose.oneoff", "").lower() == "true":
                raise ValueError("Unexpected project container; remove one-offs or orphans before checkpoint")
            if item["HostConfig"].get("Privileged"):
                raise ValueError("Privileged project container not supported")
            for mount in item.get("Mounts", []):
                if mount["Type"] == "volume" and mount["Name"] not in volumes:
                    raise ValueError("Anonymous or unregistered volume")
                if mount["Type"] == "bind" and not Path(mount["Source"]).resolve().is_relative_to(root):
                    raise ValueError("Bind mount outside persistent root")
            ref = item["Config"]["Image"]
            image_id = docker("image", "inspect", "--format", "{{.Id}}", ref, capture=True).strip()
            if image_id != item["Image"]:
                raise ValueError("Image tag changed since container creation")
            images.add(ref)
            if item["State"]["Running"]:
                running.append(item["Id"])
                services.add(service)
        for service, spec in cfg["services"].items():
            ref = spec.get("image") or project + "-" + service
            docker("image", "inspect", ref, stdout=subprocess.DEVNULL)
            images.add(ref)
        for volume in volumes:
            volume_check(project, volume, existing)
        plans.append((project, relative, volumes, sorted(images), running, sorted(services)))
    with tempfile.TemporaryDirectory(prefix=".devbox-docker-stage-", dir=root) as tmp:
        stage = Path(tmp)
        index = []
        for project, relative, volumes, images, running, services in plans:
            folder = stage / project
            folder.mkdir(mode=0o700)
            if images:
                docker("image", "save", "-o", str(folder / "images.tar"), *images)
            try:
                if running:
                    docker("stop", "--timeout", "60", *running)
                    if any(c["State"].get("ExitCode") == 137 for c in json_docker("inspect", *running)):
                        raise ValueError("Forced container shutdown; checkpoint aborted")
                for name in volumes:
                    with (folder / (name + ".tar")).open("wb") as out:
                        helper(name, True, "-cpf", "-", "-C", "/data", ".", stdout=out)
            finally:
                if running:
                    docker("start", *running)
            index.append({"project": project, "compose": relative, "volumes": volumes,
                          "running_services": services})
        (stage / "index.json").write_text(json.dumps(index, sort_keys=True))
        # Never overwrite the previous local generation until all exports succeed.
        old = root / (STATE + ".previous")
        if old.exists():
            raise ValueError("Previous Docker checkpoint needs review")
        if target.is_symlink():
            raise ValueError("Docker state directory cannot be a symlink")
        if target.exists():
            target.rename(old)
        try:
            stage.rename(target)
        except OSError:
            if old.exists():
                old.rename(target)
            raise
        if old.exists():
            shutil.rmtree(old)
    print("PASS: registered Docker images and named volumes saved")

def restore(root):
    target = root / STATE
    projects = registry(root)
    if not target.exists() and not projects:
        return
    if not target.is_dir() or target.is_symlink():
        raise ValueError("Docker checkpoint missing or invalid")
    index = json.loads((target / "index.json").read_text())
    if {p["project"]: p["compose"] for p in index} != projects:
        raise ValueError("Docker checkpoint does not match project registry")
    existing = set(docker("volume", "ls", "-q", capture=True).split())
    plans = []
    all_names = set()
    for entry in index:
        project, relative = entry["project"], entry["compose"]
        cfg, volumes = configuration(root, project, relative)
        if volumes != entry["volumes"] or existing.intersection(volumes) or all_names.intersection(volumes) or containers(project):
            raise ValueError("Restore requires fresh project and fresh, non-overlapping volumes")
        all_names.update(volumes)
        if not set(entry["running_services"]) <= set(cfg["services"]):
            raise ValueError("Invalid running services")
        folder = target / project
        for file in [folder / "images.tar", *(folder / (v + ".tar") for v in volumes)]:
            if not file.is_file() or file.is_symlink():
                raise ValueError("Missing Docker backup member")
        plans.append((entry, cfg, folder))
    ensure_helper()
    for entry, cfg, folder in plans:
        project, relative = entry["project"], entry["compose"]
        docker("image", "load", "-i", str(folder / "images.tar"))
        # Compose creates volumes with the correct ownership labels and containers without starting them.
        compose(root, project, relative, "create", "--no-build", "--pull", "never")
        existing = set(docker("volume", "ls", "-q", capture=True).split())
        for name in entry["volumes"]:
            volume_check(project, name, existing)
            with (folder / (name + ".tar")).open("rb") as data:
                helper(name, False, "-xpf", "-", "-C", "/data", stdin=data)
        if entry["running_services"]:
            compose(root, project, relative, "start", *entry["running_services"])
    print("PASS: registered Docker projects restored")

if __name__ == "__main__":
    try:
        command, directory = sys.argv[1:3]
        root = Path(directory).resolve(strict=True)
        {"save": save, "restore": restore}[command](root)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        print("Docker checkpoint failed: " + str(exc), file=sys.stderr)
        sys.exit(1)
