# Docker project persistence

The encrypted checkpoint automatically includes the images and local named volumes of registered Docker Compose projects. Register only your own development projects, not runner infrastructure.

Create `~/.config/devbox/docker-projects.tsv` with one line per project: Compose project name, a literal TAB, and the Compose file path relative to your home. For example:

```bash
mkdir -p ~/.config/devbox
printf 'myapp\tprojects/myapp/compose.yaml\n' > ~/.config/devbox/docker-projects.tsv
docker compose -p myapp -f ~/projects/myapp/compose.yaml up -d
```

Use the same project name when managing the stack. The checkpoint stops registered running containers briefly, archives local named volumes and images, then restarts the previously running containers. A forced shutdown or archive failure aborts the checkpoint instead of publishing partial data. Restore loads images, creates the stack and its named volumes, restores the volumes and starts the previously running services. Restore refuses existing projects or volumes rather than overwrite them. Audit mode does not start containers.

Use named volumes for database data, explicit image tags, and Compose configuration stored inside the persistent home. External volumes/networks, anonymous volumes, unsupported host access, standalone containers and changes made only in a container's writable layer are not supported. Bind-mounted data in the home uses the normal file checkpoint, not a database-consistent volume export. Runtime memory and open connections are not preserved. Images and volume data increase backup size; the runner needs enough disk space for staging and verification. The periodic checkpoint causes service downtime during volume copying.

Tests:
```bash
bash tests/test-docker-project-state.sh
bash tests/test-docker-databases.sh
bash tests/test-git-state.sh
python3 tests/test-release-store.py
bash tests/test-config.sh
```

The tests use disposable projects with no published ports and synthetic data. The Docker and database tests are also part of CI.
