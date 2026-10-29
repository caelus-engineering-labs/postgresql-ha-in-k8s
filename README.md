# postgresql-ha-in-k8s

PostgreSQL high availability on Kubernetes, kept as small as possible:
three PostgreSQL instances, a client that keeps writing, and a killed primary
that the cluster recovers from without help.

```bash
./demo.sh
```

That is the whole demo. It runs on any single-node cluster (Docker Desktop,
minikube, OrbStack, kind) and from Git Bash on Windows. Nothing gets built;
every image is an official one.

## What is in here

| File          | What it is                                                                 |
|---------------|-----------------------------------------------------------------------------|
| `cluster.yaml` | The namespace and one `Cluster` resource: 3 instances, 1 GiB each          |
| `writer.yaml`  | A pod that INSERTs through the `pg-rw` service twice a second, forever     |
| `demo.sh`      | Installs the operator, applies both files, kills the primary, reports      |

The HA itself comes from [CloudNativePG](https://cloudnative-pg.io/), a
Kubernetes operator for PostgreSQL. `demo.sh` installs it straight from its
official release manifest (v1.30.1) and uses its PostgreSQL 18.6 image.

## How it works

```
                      writer pod
                          |
                    Service pg-rw  ---- always points at the primary
                          |
        +-----------------+------------------+
        |                 |                  |
     pg-1 (primary) --WAL--> pg-2 (replica)  pg-3 (replica)
        \__________________________________/
                          |
               CloudNativePG operator
     watches the instances, promotes a replica when the
     primary goes, repoints pg-rw, turns the old primary
     into a replica when it comes back
```

- **Streaming replication.** The primary ships its write-ahead log to both
  replicas as it writes it. Replicas serve reads and refuse writes.
- **Failure detection and promotion.** The operator notices the primary is
  gone, picks the replica that has received the most WAL and promotes it.
- **Stable endpoint.** Clients connect to `pg-rw`, never to a pod. The
  operator moves the service to the new primary, so the client needs no
  change and no restart.
- **Self-healing.** The killed pod is recreated on its old volume, rewinds
  whatever it wrote that the new primary never saw, and rejoins as a replica.

The operator also creates `pg-ro` (replicas only, for read scaling) and `pg-r`
(any instance), plus a `pg-app` secret with the `app` user's password and a
ready-made connection URI, which is what `writer.yaml` uses.

## What `demo.sh` shows

1. Installs the operator and waits for it.
2. Applies `cluster.yaml` and waits for all three instances. Prints the pods
   with their role (`primary` / `replica`) and the services.
3. Starts the writer. Each log line says which pod accepted the row.
4. Shows replication: `pg_stat_replication` on the primary, row counts on all
   three instances, and an INSERT on a replica being refused.
5. Deletes the primary pod and prints each change of primary and cluster
   status, with seconds since the kill, until the cluster is healthy again.
6. Stops the writer and prints its log around the outage: `FAIL` lines for
   the 15 to 30 seconds without a primary (a long run is shortened to its
   first and last three), then `OK` lines answered by the new primary.
7. Checks every row the writer was told was committed is still in the table.

A full run takes about 3 to 5 minutes, most of it the first image download.
Running it again starts from a clean namespace. When you are done:

```bash
./demo.sh down
```

If your kubectl has several contexts, the script prefers `docker-desktop`.
Pick another with `KUBE_CONTEXT=minikube ./demo.sh`.

## Things to try afterwards

```bash
kubectl -n pg-ha get pods -L cnpg.io/instanceRole        # who is primary now
kubectl -n pg-ha exec -it pg-1 -c postgres -- psql -d app  # a psql shell (as postgres)
kubectl -n pg-ha get cluster pg -w                         # watch status, then in
kubectl -n pg-ha delete pod <primary>                      # another terminal, kill it again
```

Start a fresh writer with `kubectl -n pg-ha delete pod writer` and
`kubectl apply -f writer.yaml`, then follow it with
`kubectl -n pg-ha logs -f writer`.

## Asynchronous replication and lost writes

Replication here is asynchronous: the primary confirms a commit before the
replicas have it. A primary that crashes can take its last few commits with it,
and step 7 of the demo would report them. Deleting a pod lets PostgreSQL shut
down cleanly, so the demo normally reports nothing lost.

To trade some write latency for zero data loss, require one replica to confirm
every commit by adding this to the `Cluster` spec in `cluster.yaml`:

```yaml
  postgresql:
    synchronous:
      method: any
      number: 1
```

## Caveats

This is a teaching demo, not a production template. All three instances run
on one node, so it shows recovery from a dead PostgreSQL, not from a dead
machine. There are no backups, no resource limits and no monitoring.

The earlier version of this repo (Patroni, a 3-node etcd, Chaos Mesh, a custom
image on kind) is in the git history at commit `db35bbd`.
