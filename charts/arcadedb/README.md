# ArcadeDB Helm Chart

This Helm chart facilitates the deployment of [ArcadeDB](https://arcadedb.com/), an open-source multi-model database, on a
Kubernetes cluster.

## Prerequisites

- Kubernetes 1.19+
- Helm 3.0+

## Installation

To install the chart with the release name `my-arcadedb`:

```bash
helm install my-arcadedb ./arcadedb
```

The command deploys ArcadeDB on the Kubernetes cluster using the default configuration. The [Parameters](#parameters) section lists
the configurable parameters of this chart and their default values.

## Uninstallation

To uninstall/delete the `my-arcadedb` deployment:

```bash
helm uninstall my-arcadedb
```

The command removes all the Kubernetes components associated with the chart and deletes the release.

## Parameters

| Name                  | Description                                                                                         | Value                                                                                      |
|-----------------------|-----------------------------------------------------------------------------------------------------|--------------------------------------------------------------------------------------------|
| `fullnameOverride`    |                                                                                                     | `""`                                                                                       |
| `nameOverride`        | This is to override the chart name.                                                                 | `""`                                                                                       |
| `podAnnotations`      | Annotations added to every pod.                                                                     | `{}`                                                                                       |
| `podLabels`           | Labels added to every pod.                                                                          | `{}`                                                                                       |
| `podSecurityContext`  | Pod-level security context. UID/GID 1000 matches the arcadedb user in the Docker image.             | `{runAsNonRoot: true, fsGroup: 1000}`                                                       |
| `replicaCount`        | Number of replicas. Values greater than 1 enable Raft HA automatically.                             | `1`                                                                                        |
| `securityContext`     | Container-level security context.                                                                   | `{runAsUser: 1000, runAsGroup: 1000, allowPrivilegeEscalation: false, capabilities.drop: [ALL]}` |
| `terminationGracePeriodSeconds` | Time a pod gets to stop before it is killed. `null` = 150 with `arcadedb.ha.leaveOnScaleDown` on an HA release, else the Kubernetes default (30). | `null` |
| `statefulSetAnnotations` | Annotations added to the StatefulSet.                                                             | `{}`                                                                                       |
| `statefulSetLabels`   | Labels added to the StatefulSet.                                                                   | `{}`                                                                                       |

### arcadedb

| Name                                   | Description                                                        | Value                                    |
|----------------------------------------|--------------------------------------------------------------------|------------------------------------------|
| `arcadedb.configDirectory`             | Config storage directory inside the container                     | `/home/arcadedb/config`                  |
| `arcadedb.backupConfigMap`             | Name of the config map containing a [backup.json](https://docs.arcadedb.com/arcadedb/how-to/operations/auto-backup#configuration-file) configuration        |                                    |
| `arcadedb.backupDirectory`             | Directory backups are written to, passed as `-Darcadedb.server.backupDirectory` and mounted on a writable volume (see [Backups](#backups)). `""` = server default, nothing mounted | `/home/arcadedb/backups` |
| `arcadedb.mcpConfigMap`                | Name of the config map containing a [mcp-config.json](https://docs.arcadedb.com/arcadedb/reference/mcp/mcp#configuration) configuration        |                                    |
| `arcadedb.databaseDirectory`           | Database storage directory inside the container                   | `/home/arcadedb/databases`               |
| `arcadedb.defaultDatabases`            | Databases to create at startup. Empty = none.                     | `""`                                     |
| `arcadedb.extraCommands`               | Extra JVM -D arguments appended to the startup command            | `["-Darcadedb.server.mode=production"]`  |
| `arcadedb.extraEnvironment`            | Additional environment variables to pass to the ArcadeDB container | `[]`                                     |
| `arcadedb.logsDirectory`               | Directory where the server writes log files                       | `/home/arcadedb/log`                     |
| `arcadedb.installDirectory`            | Directory the ArcadeDB distribution lives in inside the image     | `/home/arcadedb`                         |
| `arcadedb.consoleWorkingDirectory`     | Writable working directory for interactive tools (console)        | `/tmp`                                   |
| `arcadedb.tmpDirectory`               | Writable dir for the PID file and `XDG_CACHE_HOME` (`""` = image defaults) | `/tmp`                         |
| `arcadedb.ha.raftStorageDirectory`     | Parent directory for per-node Raft storage                        | `/home/arcadedb/raft`                    |
| `arcadedb.ha.initialReplicas` | Number of pods in the HA server list. `null` = `replicaCount`, or `autoscaling.minReplicas` with autoscaling. See [Scaling an HA release](#scaling-an-ha-release). | `null` |
| `arcadedb.ha.leaveOnScaleDown` | Remove a pod from the Raft group when the StatefulSet is scaled below it, through a `preStop` hook. Creates a Role that can only read this StatefulSet's scale. Not available with `image.flavor=native`. | `true` |

### Scaling an HA release

These steps apply to a release that already runs with HA (`replicaCount > 1` or autoscaling) on the JVM image.

**Scaling up.** New pods join the Raft group by themselves. The HA server list is part of the pod command, so a change to it
restarts every pod. To scale without that, keep the list at the size the cluster was installed with:

```bash
helm upgrade my-arcadedb arcadedb/arcadedb --reuse-values \
  --set replicaCount=5 --set arcadedb.ha.initialReplicas=3
```

Do not set `arcadedb.ha.initialReplicas` above the number of pods a new cluster starts with. Every listed peer is a voter from
the moment the cluster forms, so 3 running pods with 5 listed peers cannot lose a single pod. The server reports pods beyond the
list with the `peers-not-in-server-list` alert in `GET /api/v1/cluster`; here it is expected.

**Scaling down.** A pod that is being removed leaves the Raft group in its `preStop` hook, after handing leadership over if it is
the leader. The hook compares the pod's ordinal with the StatefulSet's replica count, so a rolling update, a node drain, a pod
deletion, `helm uninstall` and scaling to zero keep the pod a member. If the hook cannot read the replica count, the pod stays a
member too.

Remove the peer by hand when the hook did not run: pods created by a chart version without it, `image.flavor=native`,
`arcadedb.ha.leaveOnScaleDown=false`, or a pod that was killed or lost with its node. Find its id in `GET /api/v1/cluster`, then:

```bash
curl -u root:$PASSWORD -X DELETE http://localhost:2480/api/v1/cluster/peer/<peerId>
```

Releases that ran with autoscaling on an older chart version may still count `maxReplicas` voters. Remove the peers that have no
pod the same way.

### arcadedb.logging

The image keeps `arcadedb-log.properties` in its `config/` directory, which the `arcadedb-config` volume hides. Without
the file the server falls back to the copy bundled in its jar, which writes to a fixed `./log` and ignores
`arcadedb.logsDirectory`. The chart therefore ships the file in a ConfigMap (`<fullname>-logging`), mounts it read-only
at `arcadedb.logging.mountPath` and passes `-Djava.util.logging.config.file` pointing at it. Changing
`arcadedb.logging.properties` rolls the pods through a `checksum/logging` pod annotation.

| Name                          | Description                                                                                  | Value                                        |
|-------------------------------|----------------------------------------------------------------------------------------------|----------------------------------------------|
| `arcadedb.logging.enabled`    | Ship `arcadedb-log.properties` from a ConfigMap. `false` leaves logging to the image         | `true`                                       |
| `arcadedb.logging.mountPath`  | Directory the ConfigMap is mounted at. Must be outside `arcadedb.configDirectory`            | `/home/arcadedb/logging`                     |
| `arcadedb.logging.properties` | Content of `arcadedb-log.properties` (java.util.logging format)                              | the file packaged with ArcadeDB 26.12.1      |

`${arcadedb.server.logsDirectory}` in `java.util.logging.FileHandler.pattern` resolves to `arcadedb.logsDirectory`. An
`-Djava.util.logging.config.file` in `arcadedb.extraCommands` still takes precedence, since it comes later on the
command line. For example, to log at `FINE` to the console only:

```yaml
arcadedb:
  logging:
    properties: |
      handlers = java.util.logging.ConsoleHandler
      .level = INFO
      com.arcadedb.level = FINE
      java.util.logging.ConsoleHandler.level = FINE
      java.util.logging.ConsoleHandler.formatter = com.arcadedb.utility.AnsiLogFormatter
```

### arcadedb.plugins

Enable plugins by adding a plugin entry under `arcadedb.plugins`.

| Name                                      | Description                                             | Value                  |
|-------------------------------------------|---------------------------------------------------------|------------------------|
| `arcadedb.plugins`                        | Wire-protocol and metrics plugin configuration          | `{}`                   |
| `arcadedb.plugins.bolt.enabled`           | Enable Bolt protocol support                            | not set               |
| `arcadedb.plugins.bolt.port`              | Bolt protocol port                                      | `7687` when enabled   |
| `arcadedb.plugins.gremlin.enabled`        | Enable Gremlin protocol support                         | not set               |
| `arcadedb.plugins.gremlin.port`           | Gremlin protocol port; only `8182` unless `writePortToConfig` or `portManagedExternally` is set (see below) | `8182` when enabled  |
| `arcadedb.plugins.gremlin.writePortToConfig` | Have `config-seed` write `port` into `gremlin-server.yaml` on every start (see below) | `false` |
| `arcadedb.plugins.gremlin.portManagedExternally` | Accept a `port` other than `8182` because your own `gremlin-server.yaml` sets it (see below) | `false` |
| `arcadedb.plugins.postgres.enabled`       | Enable PostgreSQL protocol support                      | not set               |
| `arcadedb.plugins.postgres.port`          | PostgreSQL protocol port                                | `5432` when enabled  |
| `arcadedb.plugins.mongo.enabled`          | Enable MongoDB protocol support                         | not set               |
| `arcadedb.plugins.mongo.port`             | MongoDB protocol port                                   | `27017` when enabled |
| `arcadedb.plugins.redis.enabled`          | Enable Redis protocol support                            | not set               |
| `arcadedb.plugins.redis.port`             | Redis protocol port                                     | `6379` when enabled  |
| `arcadedb.plugins.prometheus.enabled`     | Enable Prometheus metrics support                       | not set               |
| `arcadedb.plugins.prometheus.requireAuthentication` | Require authentication for Prometheus metrics | `true` when set       |
| `arcadedb.plugins.<custom>.enabled`       | Enable a custom plugin                                  | not set               |
| `arcadedb.plugins.<custom>.port`          | Custom plugin port, or `false` for a portless plugin   | required unless portless |
| `arcadedb.plugins.<custom>.class`         | Custom plugin implementation class                     | required              |

The Gremlin plugin takes its port from `gremlin-server.yaml` (the image's sets none, so TinkerPop's default
`8182`), not from a `-D` setting, so the chart cannot pass it on the command line. By default
`arcadedb.plugins.gremlin.port` only sets the port the Services and the NetworkPolicy expose, and any value other
than `8182` fails the render instead of pointing them at a port nothing listens on.

To run Gremlin on another port, set `arcadedb.plugins.gremlin.writePortToConfig: true` with the port you want:

```yaml
arcadedb:
  plugins:
    gremlin:
      enabled: true
      port: 8183
      writePortToConfig: true
```

The `config-seed` init container then sets the top-level `port:` key of `gremlin-server.yaml` on the config volume
to that value on every pod start (adding the key when the file has none), and leaves every other line as it is. The
server, the Services and the NetworkPolicy all follow the one value, and a later `helm upgrade` that changes it
restarts the pods with the new port. It is opt-in because it edits a file `config-seed` otherwise never touches once it
exists. It needs `initContainers.configSeed.enabled` and a volume holding `arcadedb.configDirectory` (both the
default), and it fails the render when `gremlin-server.yaml` is mounted on its own from another volume (for example
a ConfigMap `subPath`), since the server would read that file instead. Turning it off later leaves the last `port:`
written in the file: set `port` back to `8182` there, or keep the value with `portManagedExternally` below.

If you manage `gremlin-server.yaml` yourself instead, set `port:` in it (the `config-seed` init container copies the
image's file there only when it is absent, so an edited file is kept), then set `arcadedb.plugins.gremlin.port` to
the same value and `arcadedb.plugins.gremlin.portManagedExternally: true`. The chart then exposes that port without
checking it; keeping the two in step is up to you:

```yaml
arcadedb:
  plugins:
    gremlin:
      enabled: true
      port: 8183
      portManagedExternally: true
```

### arcadedb.credentials

| Name                                            | Description                                                                                                                       | Value                    |
|-------------------------------------------------|-----------------------------------------------------------------------------------------------------------------------------------|--------------------------|
| `arcadedb.credentials.rootPassword.secret.name` | Name of existing secret                                                                                                           | `nil`                    |
| `arcadedb.credentials.rootPassword.secret.key`  | Key to use in existing secret                                                                                                     | `nil`                    |
| `arcadedb.credentials.clusterToken.secret.name` | Existing secret holding the HA cluster token. `nil` uses the generated `clusterToken` key, or none with a user-supplied root password secret | `nil`                    |
| `arcadedb.credentials.clusterToken.secret.key`  | Key to use in the cluster token secret                                                                                            | `clusterToken`           |
| `arcadedb.credentials.mountPath`                | Directory the root password and cluster token are mounted at as files                                                            | `/etc/arcadedb/secrets`  |

#### Root password and HA cluster token

The root password is mounted from its Secret as a file and passed with `-Darcadedb.server.rootPasswordPath`, so it does
not appear in the process arguments (`/proc/<pid>/cmdline`, readable by anything in the pod). The `rootPassword`
environment variable is still set, for `extraCommands` that reference `$(rootPassword)`.

With HA active (`replicaCount > 1` or autoscaling), the nodes authenticate each other with a shared cluster token. Without
an explicit one, every node derives it from the root password and the cluster name with a fixed public salt, so a weak
root password makes it guessable and it cannot be rotated on its own. The chart mounts a dedicated token and passes
`-Darcadedb.ha.clusterTokenPath`:

- **Generated root password (default):** a random 64-character `clusterToken` key is added to
  `arcadedb-credentials-secret`, and kept across `helm upgrade` like the root password. Like the root password, it is
  regenerated on every render by `helm template` (e.g. ArgoCD); supply your own Secrets for GitOps workflows.
- **User-supplied root password Secret:** the token is opt-in, so an existing Secret without the key does not leave the
  pods stuck in `ContainerCreating`. Create one and point `arcadedb.credentials.clusterToken.secret` at it:

  ```shell
  kubectl create secret generic arcadedb-cluster-token --from-literal=clusterToken="$(openssl rand -hex 32)"
  helm upgrade ... --set arcadedb.credentials.clusterToken.secret.name=arcadedb-cluster-token
  ```

  Until then, on an image older than 26.11.1 the chart cannot use the password file in HA mode: those servers derive the
  token from the `arcadedb.server.rootPassword` setting only. The chart sets that setting through an environment
  variable named after it, `arcadedb.server.rootPassword` (a `secretKeyRef` to the root password Secret), which the
  server reads when no system property of that name is set, so the password still stays out of the process arguments.
  From 26.11.1 the server derives the token from the password file too, and the chart switches to the file whatever
  the token setting.

Upgrading an HA release from a chart version that did not mount a token changes the token. During the rolling restart
the restarted pods hold the new token and the others the old one, so commands forwarded between the two groups can be
rejected until the rollout completes. Rotating a dedicated token later (changing the Secret and restarting the
StatefulSet) behaves the same way.

Rotating the root password when the token is derived from it (HA, user root password Secret, no cluster token, image
26.11.1 or later) is stricter: a node refuses to start when the password behind its derived token changed. Either set
a dedicated token first (`arcadedb.credentials.clusterToken.secret`, see above), which lifts the restriction, or allow
one rotation by passing `arcadedb.ha.clusterTokenAllowRotation=true` for a single rollout and removing it afterwards:

```shell
helm upgrade ... \
  --set-string 'arcadedb.extraEnvironment[0].name=arcadedb.ha.clusterTokenAllowRotation' \
  --set-string 'arcadedb.extraEnvironment[0].value=true'
```

### image

| Name               | Description                                                                                                                                                                                      | Value          |
|--------------------|--------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------------|
| `image.registry`   | Registry for image                                                                                                                                                                               | `arcadedata`   |
| `image.repository` | Image repo                                                                                                                                                                                       | `arcadedb`     |
| `image.pullPolicy` | This sets the pull policy for images.                                                                                                                                                            | `IfNotPresent` |
| `image.tag`        | Overrides the image tag whose default is the chart appVersion (`<appVersion>-native` when `image.flavor=native`).                                                                                | `""`           |
| `image.flavor`     | `jvm` or `native` (experimental GraalVM native binary). See [Native image](#native-image).                                                                                                       | `jvm`          |
| `imagePullSecrets` | This is for the secrets for pulling an image from a private repository more information can be found here: https://kubernetes.io/docs/tasks/configure-pod-container/pull-image-private-registry/ | `[]`           |

#### Native image

ArcadeDB also publishes an experimental GraalVM native build of the server
(`arcadedata/arcadedb:<version>-native`, multi-arch). It starts faster and uses
less memory than the JVM image. Select it with:

```bash
helm install my-arcadedb arcadedb/arcadedb --set image.flavor=native
```

The native image has no shell, so the chart starts `bin/arcadedb` directly instead
of `bin/server.sh`. Compared with the JVM flavor:

- Gremlin is not included, and custom plugin classes cannot be loaded. Enabling
  `arcadedb.plugins.gremlin` or a plugin with a `class:` fails the render.
- Environment variables that only `server.sh` reads (`JAVA_OPTS`,
  `ARCADEDB_OPTS_MEMORY`, `ARCADEDB_SETTINGS`) have no effect. Pass `-D` and heap
  flags through `arcadedb.extraCommands`, e.g. `-Xmx2g`.
- `bin/console.sh` and `kubectl exec ... sh` are not available in the pod.
- The `config-seed` init container needs a shell, so it runs the JVM image of
  the same version (the server tag without `-native`), one more image pull per
  node. With an `image.tag` that does not end in `-native`, set
  `initContainers.configSeed.image.tag`, or the render fails. See
  [Default config files](#default-config-files).
- When you set `image.tag` yourself, choose the `image.flavor` that matches it
  (e.g. `image.tag=latest-native` with `image.flavor=native`).

**CPU requirements.** From 26.11.1 the native binary is compiled for a CPU baseline:
`x86-64-v3` on amd64 (AVX, AVX2, BMI1/2, FMA, MOVBE, LZCNT, F16C) and `armv8-a` on arm64, so
arm64 nodes are unaffected. On an amd64 node without those instructions the pod crashes at start.
That means Intel CPUs older than Haswell (2013), low-end Celeron/Pentium/Atom parts, AMD
Bulldozer to Steamroller, and virtual machines whose CPU model hides AVX2 (for example QEMU's
default `qemu64`). No lower-baseline image is published, so use `image.flavor=jvm` on such
nodes. To check a node: `grep -o -w -E 'avx2|bmi2|fma' /proc/cpuinfo | sort -u` should print all three.

**Upgrading an existing volume.** Every 26.11.1 image runs as `1000:1000`. Native images before
that wrote their volumes as root (amd64) or 65532 (arm64), so a volume kept across the upgrade is
not writable by the new user. Run `chown -R 1000:1000` on it once. For the config directory,
`initContainers.configDirectory` does this; for the data volume, use a one-off pod or Job that
mounts the claim.

### initContainers

| Name                                                  | Description                                                                                                  | Value             |
|-------------------------------------------------------|--------------------------------------------------------------------------------------------------------------|-------------------|
| `initContainers.configDirectory.volumeName`           | Name of the volume holding the config directory (e.g. a `volumeClaimTemplates` entry). Empty = no container. | `""`              |
| `initContainers.configDirectory.mountPath`            | Path that volume is mounted at in the ArcadeDB container: `arcadedb.configDirectory` or one of its parents.  | `""`              |
| `initContainers.configDirectory.image.registry`       | Registry for the config-chown image                                                                          | `docker.io`       |
| `initContainers.configDirectory.image.repository`     | Repository for the config-chown image                                                                        | `library/busybox` |
| `initContainers.configDirectory.image.tag`            | Tag for the config-chown image                                                                               | `1.37.0`          |
| `initContainers.configDirectory.image.pullPolicy`     | Pull policy for the config-chown image                                                                       | `IfNotPresent`    |
| `initContainers.configSeed.enabled`                   | Copy missing default config files from the server image into the config directory (`config-seed`)           | `true`            |
| `initContainers.configSeed.image.registry`            | Registry for the config-seed image. Empty = `image.registry`                                                 | `""`              |
| `initContainers.configSeed.image.repository`          | Repository for the config-seed image. Empty = `image.repository`                                             | `""`              |
| `initContainers.configSeed.image.tag`                 | Tag for the config-seed image. Empty = the server tag, without `-native` on the native flavor                | `""`              |
| `initContainers.otherContainers`                      | Additional init containers, rendered verbatim after config-chown and config-seed                             | `[]`              |

### serviceAccount

| Name                         | Description                                                                                          | Value  |
|------------------------------|------------------------------------------------------------------------------------------------------|--------|
| `serviceAccount.create`      | Specifies whether a service account should be created                                                 | `true`  |
| `serviceAccount.automount`   | Mount the ServiceAccount token into pods. Not needed, keep `false`: the scale-down hook (`arcadedb.ha.leaveOnScaleDown`) mounts its own token. | `false` |
| `serviceAccount.annotations` | Annotations to add to the service account (e.g. `eks.amazonaws.com/role-arn` for IRSA, used by the backup and restore Jobs) | `{}`    |
| `serviceAccount.name`        | The name of the service account to use.                                                               | `""`   |

### Service

### http

| Name                | Description                                                                                                                                               | Value       |
|---------------------|-----------------------------------------------------------------------------------------------------------------------------------------------------------|-------------|
| `service.http.type` | Service type. Use LoadBalancer or configure ingress for external access.                                                                                  | `ClusterIP`  |
| `service.http.port` | This sets the ports. More information: https://kubernetes.io/docs/concepts/services-networking/service/#field-spec-ports                                 | `2480`      |

### https

| Name                | Description                 | Value |
|---------------------|-----------------------------|-------|
| `service.https.port` | HTTPS / Studio port        | `2490` |

### rpc

| Name               | Description                                      | Value  |
|--------------------|--------------------------------------------------|--------|
| `service.rpc.port` | Raft gRPC port (ha-raft subsystem).              | `2434` |

### external

| Name                       | Description                                      | Value          |
|----------------------------|--------------------------------------------------|----------------|
| `service.external.enabled` | Expose all protocol ports through an external Service | `false`    |
| `service.external.type`    | External Service type                            | `LoadBalancer` |

### tls

| Name                              | Description                                      | Value                  |
|-----------------------------------|--------------------------------------------------|------------------------|
| `tls.enabled`                     | Enable TLS and mount the certificate Secret     | `false`                |
| `tls.bolt`                        | Bolt TLS mode: DISABLED, OPTIONAL or REQUIRED   | `OPTIONAL`             |
| `tls.postgres`                    | PostgreSQL TLS mode: DISABLED, OPTIONAL or REQUIRED | `DISABLED`         |
| `tls.mountPath`                   | Certificate mount path inside the container     | `/etc/certs/arcadedb`  |
| `tls.secretRef.name`              | Secret containing TLS certificates (`""` = `<fullname>-tls`) | `""`      |
| `tls.secretRef.passwordSecret.name` | Secret holding the store password (`""` = root password secret) | `""` |
| `tls.secretRef.passwordSecret.key`  | Key inside `passwordSecret.name`              | `""`                   |
| `tls.secretRef.keyStore.key`      | KeyStore key in the Secret                      | `keystore.p12`         |
| `tls.secretRef.trustStore.format` | TrustStore format                               | `JKS`                  |
| `tls.secretRef.trustStore.key`    | TrustStore key in the Secret                   | `truststore.jks`       |
| `tls.certManager.enabled`         | Create a cert-manager Certificate resource     | `false`                |
| `tls.certManager.extraDnsNames`   | Adds extra DNS names to the TLS certificate     | `[]`                   |
| `tls.certManager.issuerProvidesCA` | Set `false` for issuers without a `ca.crt` (e.g. ACME): the key store doubles as trust store | `true` |
| `tls.certManager.issuerRef.kind`  | cert-manager issuer kind                       | `ClusterIssuer`        |
| `tls.certManager.issuerRef.name`  | cert-manager issuer name (required)            | `""`                   |

### ingress

This block is for setting up the ingress for more information can be found here: https://kubernetes.io/docs/concepts/services-networking/ingress/

| Name                  | Description | Value   |
|-----------------------|-------------|---------|
| `ingress.enabled`     |             | `false` |
| `ingress.className`   |             | `""`    |
| `ingress.annotations` |             | `{}`    |

### ingress.hosts

| Name                    | Description | Value                 |
|-------------------------|-------------|-----------------------|
| `ingress.hosts[0].host` |             | `chart-example.local` |

### ingress.hosts[0].paths

| Name                                 | Description | Value                    |
|--------------------------------------|-------------|--------------------------|
| `ingress.hosts[0].paths[0].path`     |             | `/`                      |
| `ingress.hosts[0].paths[0].pathType` |             | `ImplementationSpecific` |
| `ingress.tls`                        |             | `[]`                     |

### resources

| Name        | Description                  | Value |
|-------------|------------------------------|-------|
| `resources` | Resource requests and limits | `{}`  |

### livenessProbe

This is to setup the liveness and readiness probes more information can be found here: https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/

### livenessProbe.httpGet

| Name                         | Description | Value            |
|------------------------------|-------------|------------------|
| `livenessProbe.httpGet.path` |             | `/api/v1/health` |
| `livenessProbe.httpGet.port` |             | `http`           |

### readinessProbe

This is to setup the liveness and readiness probes more information can be found here: https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/

### readinessProbe.httpGet

| Name                          | Description | Value          |
|-------------------------------|-------------|----------------|
| `readinessProbe.httpGet.path` |             | `/api/v1/ready` |
| `readinessProbe.httpGet.port` |             | `http`         |

### autoscaling

This section is for setting up autoscaling more information can be found here: https://kubernetes.io/docs/concepts/workloads/autoscaling/

| Name                                         | Description                                                                                              | Value   |
|----------------------------------------------|----------------------------------------------------------------------------------------------------------|---------|
| `autoscaling.enabled`                        | Enable HorizontalPodAutoscaler. The HA server list holds `minReplicas` pods (see `arcadedb.ha.initialReplicas`); added pods join by themselves. | `false` |
| `autoscaling.minReplicas`                    | Minimum replicas. Must satisfy Raft quorum: >= floor(maxReplicas/2)+1.                                   | `1`     |
| `autoscaling.maxReplicas`                    | Maximum replicas. Chart enforces quorum guard at render time.                                            | `5`     |
| `autoscaling.targetCPUUtilizationPercentage` |                                                                                                          | `80`    |

### storage

| Name                   | Description                                                | Value            |
|------------------------|------------------------------------------------------------|------------------|
| `volumeMounts`         | Pod volume mounts, rendered verbatim.                      | see `values.yaml` |
| `volumes`              | Pod volumes. Defaults back logs and `/tmp`; the data / config / Raft volumes come from `persistence`. | see `values.yaml` |
| `volumeClaimTemplates` | Extra per-replica PVCs, rendered after the ones generated from `persistence`. A reserved name replaces the generated claim. | `[]`       |

### persistence

Each enabled directory gets a generated per-replica `volumeClaimTemplates` entry; a disabled one falls back to an
`emptyDir` and `NOTES.txt` warns that its content is lost on Pod restart. See [Persistence](#persistence-1).

| Name                           | Description                                                                                      | Value           |
|--------------------------------|--------------------------------------------------------------------------------------------------|-----------------|
| `persistence.enabled`          | Persist the database directory with a PVC. Set false only for ephemeral/dev deployments.         | `true`          |
| `persistence.size`             | PVC size.                                                                                        | `8Gi`           |
| `persistence.accessMode`       | PVC access mode.                                                                                 | `ReadWriteOnce` |
| `persistence.storageClass`     | StorageClass name. Empty string uses the cluster default.                                        | `""`            |
| `persistence.config.enabled`   | Persist the config directory (users, groups, API tokens) with a separate PVC.                    | `true`          |
| `persistence.config.size`      | PVC size for the config directory.                                                               | `1Gi`           |
| `persistence.config.accessMode` | PVC access mode for the config directory.                                                        | `ReadWriteOnce` |
| `persistence.config.storageClass` | StorageClass name for the config PVC. Empty uses the cluster default.                        | `""`            |
| `persistence.raft.enabled`     | Persist the Raft log and snapshots with a separate PVC. Only rendered while HA is active.         | `true`          |
| `persistence.raft.size`        | PVC size for the Raft directory.                                                                 | `1Gi`           |
| `persistence.raft.accessMode`  | PVC access mode for the Raft directory.                                                          | `ReadWriteOnce` |
| `persistence.raft.storageClass` | StorageClass name for the Raft PVC. Empty uses the cluster default.                             | `""`            |
| `persistence.backups.enabled`  | Persist `arcadedb.backupDirectory` with a separate PVC. Off: a `backups` subPath of the `arcadedb-tmp` emptyDir. | `false` |
| `persistence.backups.size`     | PVC size for the backups.                                                                        | `8Gi`           |
| `persistence.backups.accessMode` | PVC access mode for the backups.                                                               | `ReadWriteOnce` |
| `persistence.backups.storageClass` | StorageClass name for the backups PVC. Empty uses the cluster default.                       | `""`            |

### networkPolicy

| Name                    | Description                                                                                                           | Value   |
|-------------------------|-----------------------------------------------------------------------------------------------------------------------|---------|
| `networkPolicy.enabled` | Create NetworkPolicy resources. Protocol ports are open to cluster traffic; Raft gRPC is restricted to ArcadeDB pods. | `false` |

### scheduling

| Name           | Description      | Value |
|----------------|------------------|-------|
| `nodeSelector` | Node selector    | `{}`  |
| `tolerations`  | Pod tolerations  | `[]`  |

### affinity

Set the anti-affinity selector scope to arcadedb servers.

| Name                                                                                  | Description | Value |
|---------------------------------------------------------------------------------------|-------------|-------|
| `affinity.podAntiAffinity.preferredDuringSchedulingIgnoredDuringExecution[0].weight` |             | `100` |

### topologySpreadConstraints

| Name                        | Description                                                         | Value |
|-----------------------------|---------------------------------------------------------------------|-------|
| `topologySpreadConstraints` | Pod topology spread constraints, rendered verbatim into the pod spec. | `[]`  |

To keep an HA release spread across availability zones (one pod per zone with 3 replicas in 3 zones):

```yaml
topologySpreadConstraints:
  - maxSkew: 1
    topologyKey: topology.kubernetes.io/zone
    whenUnsatisfiable: DoNotSchedule
    labelSelector:
      matchLabels:
        app.kubernetes.io/name: arcadedb
        app.kubernetes.io/instance: <release name>
```

The default `affinity` (preferred anti-affinity on `kubernetes.io/hostname`) still applies on top of it.
Zonal volumes (EBS, GCE PD, Azure Disk) pin a pod to the zone of its PVC: if that zone goes down, the pod stays
`Pending` until the zone returns and is not rescheduled in another zone. With 3 zones the other two pods keep the
Raft majority.

### podDisruptionBudget

A PodDisruptionBudget for the server pods, so a node drain or a cluster upgrade cannot evict enough pods at once to
lose the Raft majority. Rendered only while HA is on (`replicaCount > 1`, or `autoscaling.enabled` with
`maxReplicas > 1`), never for a single pod.

| Name                                 | Description                                                                                                   | Value  |
|--------------------------------------|---------------------------------------------------------------------------------------------------------------|--------|
| `podDisruptionBudget.enabled`        | Create the PodDisruptionBudget while HA is on.                                                                | `true` |
| `podDisruptionBudget.maxUnavailable` | Pods a voluntary disruption may take down at once (number or percentage). `1` when neither limit is set.      | `~`    |
| `podDisruptionBudget.minAvailable`   | Pods that must stay available (number or percentage). Setting both `maxUnavailable` and `minAvailable` fails the render. | `~`    |

With autoscaling, prefer `maxUnavailable`: a fixed `minAvailable` equal to the current pod count blocks every drain.

### extraManifests

| Name             | Description                                     | Value |
|------------------|-------------------------------------------------|-------|
| `extraManifests` | Include any amount of extra arbitrary manifests | `{}`  |

### backup

Backups to S3 or any S3-compatible object store, off by default. See [Backups to S3](#backups-to-s3).

| Name                                               | Description                                                                                                       | Value                   |
|----------------------------------------------------|-------------------------------------------------------------------------------------------------------------------|-------------------------|
| `backup.s3.bucket`                                 | Bucket the archives are uploaded to, and `restore.source` keys are read from. Required by `backup.cronJob`.       | `""`                    |
| `backup.s3.prefix`                                 | Key prefix in the bucket (`""` = the release name). Archives go to `<prefix>/<database>/<archive>.zip`.          | `""`                    |
| `backup.s3.region`                                 | AWS region (`AWS_REGION`). `""` = the AWS SDK default chain.                                                      | `""`                    |
| `backup.s3.endpoint`                               | Endpoint URL of an S3-compatible store (`AWS_ENDPOINT_URL`), e.g. `http://minio.minio:9000`. `""` = AWS S3.       | `""`                    |
| `backup.s3.credentials.secret.name`                | Secret holding the S3 access key pair. `""` = IRSA, EKS pod identity or the node role.                           | `""`                    |
| `backup.s3.credentials.secret.accessKeyIdKey`      | Key in the Secret holding the access key id.                                                                      | `AWS_ACCESS_KEY_ID`     |
| `backup.s3.credentials.secret.secretAccessKeyKey`  | Key in the Secret holding the secret access key.                                                                  | `AWS_SECRET_ACCESS_KEY` |
| `backup.image.registry`                            | Registry of the AWS CLI image used by the uploader and both Jobs.                                                 | `docker.io`             |
| `backup.image.repository`                          | Repository of the AWS CLI image.                                                                                  | `amazon/aws-cli`        |
| `backup.image.tag`                                 | Tag of the AWS CLI image.                                                                                         | `2.44.3`                |
| `backup.image.pullPolicy`                          | Pull policy of the AWS CLI image.                                                                                 | `IfNotPresent`          |
| `backup.uploader.intervalSeconds`                  | Seconds between two scans of `arcadedb.backupDirectory` for new archives.                                         | `30`                    |
| `backup.uploader.resources`                        | Resources of the `backup-uploader` container.                                                                     | `{}`                    |
| `backup.cronJob.enabled`                           | Run backups on a schedule and ship them to `backup.s3`. Adds the `backup-uploader` container to the pods.         | `false`                 |
| `backup.cronJob.schedule`                          | Cron schedule of the backups.                                                                                     | `0 2 * * *`             |
| `backup.cronJob.timeZone`                          | Time zone of the schedule (`""` = the kube-controller-manager's, usually UTC).                                    | `""`                    |
| `backup.cronJob.databases`                         | Databases to back up. Empty = every database on the server.                                                       | `[]`                    |
| `backup.cronJob.uploadTimeoutSeconds`              | Seconds to wait for each archive to appear in the bucket before failing.                                          | `900`                   |
| `backup.cronJob.backoffLimit`                      | Retries of a failed backup Job.                                                                                   | `0`                     |
| `backup.cronJob.activeDeadlineSeconds`             | Seconds after which a running backup Job is stopped and failed (`null` = no limit).                               | `null`                  |
| `backup.cronJob.startingDeadlineSeconds`           | Seconds a missed run may still start late (`null` = no limit).                                                    | `null`                  |
| `backup.cronJob.successfulJobsHistoryLimit`        | Finished Jobs to keep.                                                                                            | `3`                     |
| `backup.cronJob.failedJobsHistoryLimit`            | Failed Jobs to keep.                                                                                              | `3`                     |
| `backup.cronJob.resources`                         | Resources of the backup Job container.                                                                            | `{}`                    |

### restore

One-shot restore Job, off by default. See [Restoring from S3](#restoring-from-s3).

| Name                       | Description                                                                                                                                                   | Value  |
|----------------------------|---------------------------------------------------------------------------------------------------------------------------------------------------------------|--------|
| `restore.enabled`          | Render the restore Job.                                                                                                                                       | `false`|
| `restore.database`         | Name of the database to create from the backup. It must not exist.                                                                                            | `""`   |
| `restore.source`           | Archive to restore: a key in `backup.s3.bucket` (`<prefix>/<database>/<archive>.zip`) or an `s3://bucket/key` URL, both presigned by the Job, or an `http(s)` URL used as is. | `""`   |
| `restore.urlExpirySeconds` | Lifetime of the presigned URL.                                                                                                                                | `3600` |
| `restore.timeoutSeconds`   | Seconds to wait for the server to finish the restore.                                                                                                         | `3600` |
| `restore.backoffLimit`     | Retries of a failed restore Job.                                                                                                                              | `0`    |
| `restore.resources`        | Resources of the restore Job container.                                                                                                                       | `{}`   |

## observability

Opt-in, behavior-preserving observability (ArcadeDB 26.7.1+). Every knob below defaults off; existing deployments are unchanged.

### observability.metrics

| Name                                                                    | Description                                                   | Value                         |
|-------------------------------------------------------------------------|---------------------------------------------------------------|-------------------------------|
| `observability.metrics.prometheus.serviceMonitor.enabled`              | Create a Prometheus Operator ServiceMonitor                   | `false`                       |
| `observability.metrics.prometheus.serviceMonitor.interval`             | Scrape interval                                               | `30s`                         |
| `observability.metrics.prometheus.serviceMonitor.scrapeTimeout`        | Scrape timeout (empty = Prometheus default)                   | `""`                          |
| `observability.metrics.prometheus.serviceMonitor.path`                 | Metrics path                                                  | `/prometheus`                 |
| `observability.metrics.prometheus.serviceMonitor.labels`               | Extra labels (e.g. release: kube-prometheus-stack)            | `{}`                          |
| `observability.metrics.prometheus.serviceMonitor.annotations`          | Extra annotations                                             | `{}`                          |
| `observability.metrics.prometheus.serviceMonitor.relabelings`           | Prometheus relabelings                                        | `[]`                          |
| `observability.metrics.prometheus.serviceMonitor.metricRelabelings`     | Prometheus metric relabelings                                 | `[]`                          |
| `observability.metrics.prometheus.serviceMonitor.basicAuth.enabled`     | Scrape with basic auth                                        | `false`                       |
| `observability.metrics.prometheus.serviceMonitor.basicAuth.secretName`  | Secret with scrape credentials (username + password keys)     | `""`                          |
| `observability.metrics.prometheus.serviceMonitor.basicAuth.usernameKey` | Secret key holding the username                               | `username`                    |
| `observability.metrics.prometheus.serviceMonitor.basicAuth.passwordKey` | Secret key holding the password                               | `password`                    |
| `observability.metrics.prometheus.podAnnotations.enabled`              | Add prometheus.io/* scrape annotations to pods                | `false`                       |
| `observability.metrics.prometheus.podAnnotations.path`                 | Scrape path annotation value                                  | `/prometheus`                 |
| `observability.metrics.prometheus.podAnnotations.port`                 | Scrape port (empty = service.http.port)                       | `""`                          |
| `observability.metrics.otlp.enabled`                                   | Enable the OTLP metrics registry                              | `false`                       |
| `observability.metrics.otlp.endpoint`                                  | OTLP/HTTP metrics endpoint                                    | `http://localhost:4318/v1/metrics` |

### observability.tracing

| Name                              | Description                           | Value                   |
|-----------------------------------|---------------------------------------|-------------------------|
| `observability.tracing.enabled`   | Enable distributed tracing             | `false`                 |
| `observability.tracing.endpoint`  | OTLP/gRPC trace endpoint               | `http://localhost:4317` |
| `observability.tracing.samplingRate` | Parent-based sampling ratio [0.0, 1.0] | `0.0`              |

### observability.logging

| Name                                | Description                                              | Value   |
|-------------------------------------|----------------------------------------------------------|---------|
| `observability.logging.format`      | Log format: text or json                                 | `text`  |
| `observability.logging.includeTrace` | Append [traceId=…] to text logs while a trace is active | `false` |

### observability.health

| Name                                       | Description                                                                                                  | Value   |
|--------------------------------------------|--------------------------------------------------------------------------------------------------------------|---------|
| `observability.health.readinessRequiresHA` | /api/v1/ready waits for Raft join and catch-up. `null` = on whenever HA is active; an explicit `true`/`false` wins | `null` |
| `observability.health.readinessHAMaxLag`   | Max Raft log entries a follower may lag behind commit index and still report Ready (requires readinessRequiresHA) | `100` |

Specify each parameter using the `--set key=value[,key=value]` argument to `helm install`. For example:

```bash
helm install my-arcadedb ./arcadedb --set image.tag=21.11.1
```

Alternatively, a YAML file that specifies the values for the parameters can be provided while installing the chart. For example:

```bash
helm install my-arcadedb ./arcadedb -f values.yaml
```

## Persistence

The chart ships five reserved volumes, mounted (through `volumeMounts`) at the directories the server actually uses:

| Volume            | Mount path                 | Contents                       | Backed by default with                        |
|-------------------|----------------------------|--------------------------------|-----------------------------------------------|
| `arcadedb-data`   | `/home/arcadedb/databases` | Databases                      | PVC (`persistence.enabled`, 8Gi)              |
| `arcadedb-config` | `/home/arcadedb/config`    | Users, groups, tokens, settings | PVC (`persistence.config.enabled`, 1Gi)       |
| `arcadedb-raft`   | `/home/arcadedb/raft`      | Raft log and snapshots (HA)    | PVC while HA is active (`persistence.raft.enabled`, 1Gi), else `emptyDir` |
| `arcadedb-logs`   | `/home/arcadedb/log`       | Server logs                    | `emptyDir`                                    |
| `arcadedb-tmp`    | `/tmp`                     | Scratch space                  | `emptyDir`                                    |

`arcadedb.backupDirectory` (`/home/arcadedb/backups`) gets its own mount too, described under [Backups](#backups).

For each enabled `persistence.*` directory the chart generates a per-replica `volumeClaimTemplates` entry of the same
name, which the StatefulSet mounts in place of a pod volume. Setting a flag to `false` backs that directory with an
`emptyDir` instead, and `NOTES.txt` warns that its content is lost when a Pod restarts. Raft storage is only used while
HA is active (`replicaCount > 1` or `autoscaling.enabled`), so a single node gets no Raft PVC.

To back a reserved directory yourself, either declare a `volumeClaimTemplates` entry with its name (it replaces the
generated claim, whatever the flag says), or add a non-`emptyDir` entry with its name to `volumes`, such as a
`hostPath` or an existing `persistentVolumeClaim`. An `emptyDir` entry for a reserved name in `volumes` is dropped
while its persistence flag is on, so a values file copied from an older chart, which listed all five as `emptyDir`,
still gets the PVCs.

```yaml
persistence:
  size: 50Gi
  storageClass: fast-ssd

volumeClaimTemplates:
  # extra per-replica claim under your own name, with a matching volumeMounts entry
  - metadata:
      name: arcadedb-replication
    spec:
      accessModes: [ReadWriteOnce]
      resources:
        requests:
          storage: 20Gi
```

### Backups

The server writes backups (scheduled through `arcadedb.backupConfigMap`, or taken with `BACKUP DATABASE`) to
`arcadedb.backupDirectory`, which the chart passes as `-Darcadedb.server.backupDirectory` and mounts on a writable
volume, since the root filesystem is read-only:

- by default, a `backups` subPath of the `arcadedb-tmp` `emptyDir`: writable, but lost with the Pod. `NOTES.txt` warns
  when `arcadedb.backupConfigMap` schedules backups there;
- with `persistence.backups.enabled=true`, a generated per-replica `arcadedb-backups` PVC;
- a `volumeClaimTemplates` or `volumes` entry named `arcadedb-backups` is mounted there instead of either;
- a `volumeMounts` entry that already covers the directory (for example a shared NFS volume) wins, and the chart mounts
  nothing.

The directory must be outside `arcadedb.databaseDirectory`, where the server would open it as a database; rendering
fails otherwise. Backups on a PVC still live in the same cluster and storage as the data: copy them elsewhere for disaster recovery.

### Backups to S3

The server cannot write a backup to S3, and it writes each archive on the pod that took it: the Raft leader on HA
(the server forwards `trigger backup` there), under `arcadedb.backupDirectory/<database>/`. No HTTP endpoint serves a
backup file. With `backup.cronJob.enabled=true` the chart therefore adds two pieces:

- a `backup-uploader` container in every ArcadeDB pod. It mounts `arcadedb.backupDirectory` read-only and, every
  `backup.uploader.intervalSeconds`, uploads each `<database>/<name>.zip` it has not uploaded yet to
  `s3://<bucket>/<prefix>/<database>/<name>.zip`. The server writes an archive under a `.partial` name and renames it
  once complete, so only whole archives are uploaded. It also ships the archives of the server's own schedule
  (`arcadedb.backupConfigMap`). A pod that is recreated uploads the archives still on its volume again, to the same
  keys;
- a CronJob that runs `trigger backup <database>` through the HTTP service for every database (or
  `backup.cronJob.databases`), then waits until the archive is in the bucket. It exits non-zero if any backup or
  upload fails, so the Job status and `kube_job_status_failed` are the backup success signal: alert on them.

Enabling the CronJob adds a container to the pods, so it restarts them. Run a backup now with
`kubectl create job --from=cronjob/<fullname>-backup backup-now`.

Credentials:

- **S3**: a Secret with the access key pair, read into the `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` env vars
  (never arguments), or, with `backup.s3.credentials.secret.name` empty, IRSA or EKS pod identity on the chart's
  ServiceAccount, which the pods and the Jobs run as:

  ```yaml
  serviceAccount:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/arcadedb-backup
  backup:
    s3:
      bucket: my-arcadedb-backups
      region: eu-west-1
    cronJob:
      enabled: true
  ```

  The uploader needs `s3:PutObject` on `<bucket>/<prefix>/*`; the backup Job `s3:GetObject` there (to check the
  upload; add `s3:ListBucket` on the bucket to get "not found" instead of "forbidden" in its log); the restore Job
  `s3:GetObject` (its presigned URL carries its permissions).
- **ArcadeDB**: the Jobs authenticate as `root` with the root password Secret, mounted as a file and sent in a header
  file, never as an argument. Not with the HA cluster token: a follower forwarding the command to the leader refuses
  it. If you change the root password on the server, update the Secret too.

Retention: the server prunes its local copies by its own policy (`backupConfigMap`). The chart never deletes from
the bucket: set a lifecycle rule on the bucket, for example on AWS:

```bash
aws s3api put-bucket-lifecycle-configuration --bucket my-arcadedb-backups --lifecycle-configuration '{
  "Rules": [{"ID": "expire-arcadedb-backups", "Status": "Enabled",
             "Filter": {"Prefix": "my-release/"}, "Expiration": {"Days": 30}}]}'
```

Keep the local retention shorter than the bucket's: an archive the bucket expired is uploaded again if it is still
on the volume when its pod is recreated.

### Restoring from S3

`restore.enabled=true` renders a one-shot Job that runs `restore database <restore.database> <url>`. The URL is a
presigned GET URL for `restore.source` (a key in `backup.s3.bucket`, or `s3://bucket/key`), or `restore.source`
itself when it is an `http(s)` URL. The server forwards the command to the leader, which downloads the archive into a
new database; on HA it then creates the database on every node and makes each one install a copy of it, so the
restored database is replicated cluster-wide when the Job succeeds. The database must not exist: restore under a new
name, or drop the old one first.

```bash
helm upgrade my-release arcadedb/arcadedb --reuse-values \
  --set restore.enabled=true --set restore.database=Universe2 \
  --set restore.source=my-release/Universe/Universe-backup-20261218-020000123.zip
kubectl logs -f job/$(kubectl get jobs -l app.kubernetes.io/component=restore -o jsonpath='{.items[0].metadata.name}')
# afterwards, remove the Job:
helm upgrade my-release arcadedb/arcadedb --reuse-values --set restore.enabled=false
```

Set `restore.enabled=false` once the restore is done. The Job is named after a hash of its pod template
(`<fullname>-restore-<hash>`): a Job cannot be changed, so another restore is another Job, and helm deletes the
previous one. An upgrade that changes nothing in the Job does not run it again, but one that does (another chart
version, other `backup.s3` or `restore` values) creates a new Job while `restore.enabled` is still true, and so does
deleting the Job by hand: that Job runs the restore again and fails, because the database exists.

The server downloads only from public hosts: it refuses private, loopback and link-local addresses, which includes
an in-cluster store (MinIO) and an S3 interface VPC endpoint. For those, add
`-Darcadedb.server.restoreImportAllowLocalUrls=true` to `arcadedb.extraCommands` (keeping its other entries). That
lets any root user make the server read local files and internal URLs through `restore database` and
`import database`, so prefer a public endpoint or remove the flag after the restore.

### Upgrading to 26.12.1

Server changes that affect an existing release:

- **No rollback by default.** A database opened read-write by 26.12.1 is labelled with a newer format that ArcadeDB
  26.8.1 to 26.11.x refuse to open. Back up before upgrading. To stay able to roll back, add
  `-Darcadedb.serializer.fixedWidthFloatArrays=false` to `arcadedb.extraCommands` (keeping its other entries) in
  the same `helm upgrade`; setting it after the first start does not remove the label.
- **Remote JMX is off.** Earlier images opened it without authentication on ports 9999 and 9998. To open it again,
  set `ARCADEDB_JMX` in `arcadedb.extraEnvironment`, with authentication and SSL on (JVM flavor only).
- **No JDK tools in the image.** The JVM image ships a JRE: `jcmd`, `jstack` and `jmap` are gone.
- **The JVM exits on `OutOfMemoryError`**, so Kubernetes restarts the container instead of leaving a half-alive node
  (JVM flavor only; setting `JAVA_OPTS_SCRIPT` replaces this default).
- **Local file imports need root.** `IMPORT DATABASE` and `LOAD CSV` refuse local paths to non-root users unless
  `arcadedb.server.security.importAllowedLocalPaths` lists the directory.
- **Leader hand-off on shutdown.** An HA leader now transfers leadership before stopping. The default timeouts fit
  in the Pod's 30 s termination grace period.

### Upgrading from 26.10.2 or earlier

Charts from the volumes refactor (#19) up to 26.10.2 ignored `persistence.*` and kept databases, config and Raft
state on `emptyDir`, so those releases lose their data on every Pod restart. This chart moves them to PVCs, and a
StatefulSet's `volumeClaimTemplates` cannot change in place: `helm upgrade` fails with
`spec.volumeClaimTemplates: ... field is immutable`. To upgrade:

1. Back up every database you need (for example with `BACKUP DATABASE`, or by exporting it); the new PVCs start empty.
   Users and API tokens in the config directory are not carried over either.
2. Delete the StatefulSet and its Pods: `kubectl delete statefulset <release>-arcadedb`.
3. Run `helm upgrade`. The Pods are recreated with their PVCs.
4. Restore the databases and recreate users and tokens.

To keep the previous ephemeral behaviour instead, upgrade with `persistence.enabled=false`,
`persistence.config.enabled=false` and `persistence.raft.enabled=false`; nothing about the StatefulSet's claims
changes then. The same immutability applies later: turning a `persistence.*` flag on or off, changing a PVC size,
or switching between a single node and HA (which adds or removes the Raft claim) on an installed release needs the
StatefulSet recreated the same way. The PVCs themselves are kept when the StatefulSet or the release is deleted;
remove them with `kubectl delete pvc` once the data is no longer needed.

If you change `arcadedb.databaseDirectory`, `arcadedb.configDirectory`, `arcadedb.logsDirectory`, or
`ha.raftStorageDirectory`, update the corresponding `volumeMounts` path to match.
`arcadedb.configDirectory` is passed to the server as `-Darcadedb.server.configDirectory`, which needs ArcadeDB
26.10.1 or later: an older `image.tag` ignores it and keeps using `<rootPath>/config`. With
`readOnlyRootFilesystem` enabled, rendering fails if no `volumeMounts` entry covers that directory. A relocated
config directory is seeded by the `config-seed` init container like the default one (see
[Default config files](#default-config-files)).

### Default config files

The volume mounted at `arcadedb.configDirectory` hides the files the image ships in
`<installDirectory>/config`. Two of them change the server's behaviour when they are missing:

- `server-groups.json`: without it the server uses a built-in default that has no `readonly` group.
- `gremlin-server.yaml`, with `gremlin-server.properties` and `gremlin-server.groovy`: without them the Gremlin
  plugin logs `Cannot find Gremlin Server configuration file` and starts from an empty configuration (no
  `graph`, no ArcadeDB serializers). Only matters with `arcadedb.plugins.gremlin.enabled`.

The chart adds a `config-seed` init container that runs the server image itself (same registry, repository and
tag, so the defaults match the server version), mounts the volume holding the config directory at
`/config-seed` so the image's own `config/` stays visible, and copies each of those files that the config
directory does not hold yet. A file that already exists is never overwritten, so changes made at runtime or by
hand survive restarts. The one exception is opt-in: with `arcadedb.plugins.gremlin.writePortToConfig` it sets the
top-level `port:` of `gremlin-server.yaml` on every start (see [arcadedb.plugins](#arcadedbplugins)). The logging files are not seeded: the chart ships
`arcadedb-log.properties` from a ConfigMap (see `arcadedb.logging`). The container uses `securityContext`, so
it runs as the ArcadeDB user, and it runs after `config-chown` when that one is enabled.

Native images before 26.12.1 have no shell, so with `image.flavor=native` `config-seed` runs the JVM image of the same
version instead: same registry and repository, the server tag without its `-native` suffix (`26.10.2-native`
becomes `26.10.2`, `latest-native` becomes `latest`). Both images ship the same `config/` and run as 1000:1000.
This costs one more image pull per node. When `image.tag` does not end in `-native`, the JVM tag cannot be
derived and the render fails: set `initContainers.configSeed.image.tag` (and `.registry` / `.repository` for a
different location) to the JVM image of the same ArcadeDB version. The same three values override the
config-seed image on the JVM flavor too.

It is skipped when no `volumeMounts` entry holds `arcadedb.configDirectory`, and when
`initContainers.configSeed.enabled` is `false`.

**Existing installs.** A release installed with an earlier chart version gets the files on the first start
after the upgrade, unless its config volume already holds them. If the volume already holds a
`server-groups.json` without the `readonly` group (for example one saved from the built-in default), the init
container keeps it: add the group by editing the file and restarting the pod, or delete the file and restart
the pod to have it seeded again (this drops any group added since).

### Config Directory Permissions

ArcadeDB runs as a non-root user. When the config directory lives on a persistent volume, Kubernetes can create
it owned by root, typically while mounting `backup.json` or `mcp-config.json` (from `arcadedb.backupConfigMap` /
`arcadedb.mcpConfigMap`) into it. ArcadeDB then cannot write users or server settings and crash-loops.

Set `initContainers.configDirectory.volumeName` to the name of that volume and
`initContainers.configDirectory.mountPath` to the path it is mounted at in the ArcadeDB container (the
`mountPath` of its `volumeMounts` entry). The chart then adds a `config-chown` init container that mounts the
volume at the same path, creates `arcadedb.configDirectory` if it is missing, and chowns it to
`securityContext.runAsUser:securityContext.runAsGroup` (falling back to `podSecurityContext.fsGroup` for the
group). It chowns on every start, so it also repairs a directory that is already root-owned. Rendering fails if
`mountPath` is not `arcadedb.configDirectory` or one of its parents, or if `securityContext.runAsUser` is unset.

```yaml
# arcadedb-config is a generated PVC by default (persistence.config.enabled)
initContainers:
  configDirectory:
    volumeName: arcadedb-config
    mountPath: /home/arcadedb/config
```

The container runs as root with all capabilities dropped except `CHOWN` and `DAC_OVERRIDE`, so it is not
admitted in namespaces enforcing the `restricted` Pod Security Standard. Override
`initContainers.configDirectory.image` to pull from a private registry. Init containers listed in
`initContainers.otherContainers` are rendered verbatim after `config-chown`.

## Console

Run the interactive console inside a pod:

```bash
kubectl exec -it <release>-arcadedb-0 -- bin/console.sh
```

The console keeps a command history in `.history`, resolved against the JVM working directory. The image's working
directory is the install directory, which is unwritable because the chart defaults to
`securityContext.readOnlyRootFilesystem: true` — so the console would warn `Failed to save history` after every command.

To avoid that, the chart exports `ARCADEDB_SETTINGS=-Duser.dir=<arcadedb.consoleWorkingDirectory>`, which both
`bin/console.sh` and `bin/server.sh` splice into their `java` command line. The history file therefore lands in
`/tmp/.history`, backed by the ephemeral `arcadedb-tmp` volume, with `0600` permissions.

The server itself is unaffected: its startup command passes `-Duser.dir=<arcadedb.installDirectory>` after the
environment variable, so it keeps resolving `config/` and `backups/` exactly where it always has.

Point `arcadedb.consoleWorkingDirectory` at another writable mount to keep the history elsewhere, or set it to `""` to
drop both settings.

## TLS And Certificates.

TLS can be enabled for those protocols that support it by setting `tls.enabled` to `true`.

A key Store and trust Store are required from a secret. The keystore must be in `PKCS12` format.
The trust store defaults to `JKS` in line with Java defaults but `PKCS12` is supported - set `tls.secretRef.trustStore.format`.

The store password is read from a Secret through a `secretKeyRef`, so it never appears in the pod spec. It is exported as
two environment variables named after the server settings, `arcadedb.ssl.keyStorePassword` and
`arcadedb.ssl.trustStorePassword`, which the server reads when no system property of that name is set. It is not passed as
a `-D` argument: Kubernetes expands `$(VAR)` references into the argument itself, which would make the password readable
through `/proc/<pid>/cmdline` by anything in the pod.

The store password defaults to the root password Secret. Prefer a dedicated one, set through `tls.secretRef.passwordSecret`,
so that the root password is not shared with the key store and trust store.

The chart supports using `cert-manager` to create a certificate with the correct stores. Set the `tls.certManager` values
(`issuerRef.name` is required). The certificate covers the headless, `-http` and (when enabled) `-external` services plus
every pod FQDN; add more names with `tls.certManager.extraDnsNames`. cert-manager only writes `truststore.p12` when the
issuer returns a CA certificate, so for issuers that do not (e.g. ACME) set `tls.certManager.issuerProvidesCA` to `false`.

## Ingress And External Access

This chart provides support for exposing ArcadeDB outside the cluster:

1. Ingress resource. To enable Ingress, set `ingress.enabled` to `true` and configure the
`ingress.hosts` parameter. For example:

    ```yaml
    ingress:
      enabled: true
      hosts:
        - host: arcadedb.local
          paths: [ ]
    ```

1. HTTP service as `NodePort` or `LoadBalancer`. Set `service.http.type` accordingly.
1. All protocol ports as `NodePort` or `LoadBalancer`. Set `service.external.enabled` to `true`.
This exposes HTTP, HTTPS (if `tls.enabled` is `true`) and all plugins with a `port`.

## Resources

Resource requests and limits are unset by default for dev/Minikube compatibility. For production, set them via:

```yaml
resources:
  requests:
    cpu: 500m
    memory: 2Gi    # matches -Xms2G set by ARCADEDB_OPTS_MEMORY in the Docker image
  limits:
    memory: 4Gi    # no CPU limit - avoids throttling JVM GC pauses
```

## Notes

After installing the chart, you can access ArcadeDB by running the following command:

```bash
kubectl get --namespace default service arcadedb-http
```

Replace `arcadedb-http` with your release name if it's different. The command retrieves the service details, including the IP
address and port, which you can use to connect to ArcadeDB.
