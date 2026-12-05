# Health checks

`make check-health` answers "is everything on this node up?" with one report for the base and apps stacks. It is derived from the compose files, so a new service is checked with no second edit. This page records why it is built that way and how to read it.

## Use

```bash
make check-health                  # every node in [rpi_nodes]
make check-health HOST=rpi-home    # one node, by inventory node name
make check-urls HOST=rpi-home      # same check, old name; HOST defaults to the active node
```

It runs `scripts/check_health.sh` on the node over ssh and reads the compose files deployed there (`/opt/stacks/<stack>/compose.yml`). Exit status is non-zero when any service fails. `scripts/check_health.sh --list` on a node prints what was derived without probing anything.

For each service it reports:

| Column | Meaning |
| --- | --- |
| Container | `docker inspect` state, plus the health status when the image defines a health check |
| Direct | The first published port: an HTTP answer for a service with a Traefik router, a TCP connect for the rest (Postgres, Redis) |
| Traefik | The router hostname, requested through this node's own Traefik (`--resolve host:443:127.0.0.1`), so DNS and Tailscale are not involved |
| Result | `OK` or `FAIL`; each failure is then listed with its endpoint and likely causes |

An answer counts as up when it is 2xx, 3xx, 401 or 403 (redirects and login walls are normal for these apps). Anything else is a failure.

Retrying while starting: a service is polled up to `CHECK_RETRIES` times (default 6), `CHECK_DELAY` seconds apart (default 5), while it is in a start-up state: container `restarting` or health `starting`, no answer on its port, or Traefik answering 404, 502, 503 or 504 (Traefik takes a few seconds to pick up a new container). A container that is missing, created, exited, paused or unhealthy is reported at once; waiting will not fix it.

The apps stack is checked only on a node whose `local.env` has `APPS_ENABLED=true` (the same rule as the deploy), so the standby is reported as base only, not as ten services down. The compose file of the apps stack is present on the standby, so its presence cannot be the signal.

## Which source of truth: the comparison

Issue #17 asked which of three sources should define "the set of services and their endpoints". The evidence below is from the compose files in this repo and a read-only look at `rpi-home` (hostname `merry`, 13 containers) on 2026-12-05.

| | (a) Compose `healthcheck:` | (b) Published ports | (c) Traefik router labels |
| --- | --- | --- | --- |
| Services covered in the compose files | 0 of 13 | 13 of 13 (10 apps and Traefik publish to the host; Postgres and Redis publish on 127.0.0.1) | 11 of 13 (10 apps and the Traefik dashboard; Postgres and Redis have none) |
| Live on `merry` | 6 of 13 containers report health (Mealie, Wallos, Sterling PDF, Open WebUI, Homarr, Paperless), all from the **image**, none from compose. The other 7 report nothing | 10 of 10 apps answered on `localhost:<port>` (200, or a 302/307 to a login page); Postgres and Redis accept TCP only | 11 of 11 hostnames answered over HTTPS through Traefik with a valid certificate (200, 302 or 307) |
| Says what to test | Only the container's own view, run inside it | The host port, but not whether it speaks HTTP or something else | The hostname a user actually types |
| Says what "up" looks like | Pass or fail | No: redirects (302, 307) and 401 are normal and have to be allowed for | No, same |
| Catches a Traefik fault (the Nov 2026 "every hostname 404") | No | No: it goes around Traefik | Yes |
| Catches an app fault | Only where defined | Yes | Yes, but a failure does not say whether the app or Traefik is at fault |
| Needs extra inputs | Writing 13 health checks, and the images are unpinned (`:latest`) so a baked-in check can change under us | None | `DOMAIN`, read from the stack's `.env` as the compose-deploy role already does |

Reading of the evidence:

- (a) fails on coverage: nothing in the compose files to derive from. Adopting it means authoring a health check per service, tuned to each image, and a Docker health check never restarts a container anyway. It is still worth showing when an image reports one, and the check does.
- (b) is the only source that covers all 13 services, and it tests the service without any proxy, DNS or certificate in the way. Its weakness is that a port number alone does not say HTTP or TCP, nor what status is normal.
- (c) is the only source that tests the path a user takes, which is where the one real incident (old Traefik, every host 404) happened. It cannot cover Postgres and Redis and cannot by itself separate an app fault from a proxy fault.

### Recommendation

Use the compose files as the one source, as follows:

1. The **service list** is every key under `services:` in each deployed `compose.yml`. Every service gets a container check (state, and health when the image reports it). This is what makes the check cover all 13.
2. The **primary endpoint** is the published port (b). A service with a router label is an HTTP app; one without is checked by TCP connect. Postgres and Redis are therefore covered with no special case.
3. The **router hostname** (c) is a second probe, through Traefik. Its job is to separate faults: port OK but hostname 404 or 502 means Traefik (or its labels, or the network); port not answering means the app. This is what turns "DOWN" into a likely cause.
4. Compose health checks (a) are not a source. Where an image reports health, it is shown and an `unhealthy` container fails the check.

The rule is in the compose files only: add a service with `ports:` and Traefik labels and it appears in the report on the next run, with no edit to the check.

## Known limits

- Containers on the node that are not in any compose file (for example a stray `docker run`) are not reported.
- The parser reads the forms used here: list or map `labels:`, short or long `ports:`. A published port written as a variable (`"${PORT}:80"`) cannot be known without the env file and is flagged as a warning, not silently dropped.
- Without `container_name:` the container is looked up as `<stack>-<service>-1` (the compose default project name). Every service here sets `container_name`.
- Only the first published port of a service is probed, and only the first `Host(...)` of its router.
- Needs `DOMAIN` for the Traefik probe: read from the environment, else from `/opt/stacks/<stack>/.env`. If neither has it, that probe is skipped with a note and the rest still runs.
- A service whose `ports:` is not published on this node (for example behind another proxy) shows no Direct result; the container and Traefik checks still run.

## Tests

`tests/test_check_health.sh` runs the real script against a fixture stacks directory with stand-ins for `docker` and `curl` (and real local sockets for the TCP case), so no Docker or network is needed. One test parses the real `stacks/*/compose.yml` and asserts all 13 services and their published ports, which guards the parser against the actual files.
