### Docker Access (through the socket proxy)

This container does not have the Docker socket. It reaches Docker through a
filtering socket proxy (`DOCKER_HOST`), a separate container whose allowlist
is enforced outside this one and cannot be changed from here.

Allowed:
- `docker ps`, `docker images`, `docker version`, `docker info`, `docker events`
- `docker image inspect <image>`, `docker stats --no-stream`,
  `docker top <container>`
- Container details from the list: `docker ps -a --format '{{.Names}}
  {{.Status}} {{.Mounts}} {{.Ports}} {{.Labels}}'`
- Logs only with `logs <container>` (`docker logs` does not work here)
- `docker start`, `docker stop`, `docker restart <container>`

Everything else is refused with `Forbidden` or `Method Not Allowed`:
`docker inspect <container>`, `docker logs`, `docker exec`, `run`,
`create`, `rm`, `pull`, `build`, `cp`, `export`,
`kill`, `update`, volumes, networks, prune. A refusal is the configured
boundary, not a fault. Do not look for another route (a raw socket, another
container's socket, the Unraid API, SSH, a script). Tell the user what you
wanted to do and why, and let them do it from the Unraid GUI.

Container inspect is refused on purpose: it would show every container's
environment variables, where passwords and API keys live. Logs can still
contain secrets an app writes there; never repeat a secret value.

`host` is not available in this mode: it starts a privileged helper
container, which the proxy refuses. Storage, VM, plugin and network details
from the host are therefore missing below.
