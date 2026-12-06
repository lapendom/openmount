# Local dummy cloud backends

Zero-cloud development: S3-compatible and SFTP backends served by
rclone containers on the svr1 Docker engine, reached from the Mac over
the tailnet. Every wizard flow (add drive, test connection, mount,
read, write, remove) works end to end without a real cloud account.

## Usage

```bash
make dev-backend         # start + seed (idempotent)
make dev-backend-stop
make dev-backend-logs
```

## Wizard values (the "dummy driver")

| Provider | Values |
|---|---|
| S3 | service: S3-compatible, access key: `openmount`, secret: `openmount-dev-secret`, endpoint: `http://100.116.88.76:9000`, **Remote folder: `openmount-dev`** (the bucket - the S3 root lists buckets as folders, so scope the drive to the bucket to read and write the seeded files) |
| SFTP | host: `100.116.88.76`, port: `2222`, user: `foo`, password: `pass` |

The seed creates an `openmount-dev` bucket with `README.txt` and
`docs/report.txt`, and `hello.txt` on the SFTP side.

## Details

- The containers run rclone itself as the server
  (`rclone serve s3` / `rclone serve sftp`) on the machine's default
  docker context (the svr1 engine), which is why the ports bind on
  that host and the app reaches them via the tailnet address
  (override with `DEV_BACKEND_HOST` when seeding).
- Data persists in named volumes (`openmount-s3-data`,
  `openmount-sftp-data`); `docker compose down -v` wipes it.
- Verified round trip from the Mac: nfsmount of the S3 remote, read
  `README.txt`, write `mac-write.txt`, both visible on the server
  after the VFS write-back delay (default 5 s).
- The GUI harness S3 flows target this backend (correct credentials
  for happy-path flows; wrong secret for the D1 failure flow, which
  then carries a REAL rclone error cause).
- Verified through the real app GUI (wizard -> Test Connection ->
  Add Drive -> mount): Test Connection passed, the drive mounted at
  the custom path, `README.txt` was readable through the volume, and
  the app managed its own isolated `rclone.conf` section end to end.
  Scope the drive with Remote folder `openmount-dev` to write.
