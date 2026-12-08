### Docker Access

Docker socket is mounted. You can manage all containers on this server:
`docker ps`, `docker logs`, `docker inspect`, `docker stop/start/restart`,
`docker pull`, `docker create`, `docker rm`, `docker exec`.

Host-level commands run through the `host` wrapper:
```
host zpool status
host sh -c 'ls /boot/config/plugins/*.plg'
```

`host-status` prints a fresh read-only overview of the host (system, ZFS
pools with `zpool status`, btrfs, array with parity check and per-disk
status, SMART health per disk, shares, VMs, plugins, network) in one call.
It wakes spun-down disks; use it when debugging, not routinely.
