# Redis Cluster Lifecycle Tool
     2
     3 This tool manages the complete lifecycle of a six-node Redis Cluster:
     4 provisioning from scratch, seeding and verifying data, performing a
     5 zero-downtime rolling upgrade, and running post-upgrade health checks.
     6 Every operation is driven through a single CLI called redis-tool, which
     7 orchestrates Ansible playbooks over SSH against containerized nodes.
     8
     9 The infrastructure is intentionally designed to mirror production: six
    10 containers each run a clean Ubuntu 22.04 base with an SSH server, no
    11 Redis pre-installed. Ansible connects from the host, installs Redis from
    12 source, and manages the cluster exactly as it would against real servers.
    13 There is no docker exec, no shortcuts, no manual redis-cli during any
    14 operation.
    15
    16 ---
    17
    18 ## Infrastructure
    19
    20 ### Bringing up the container environment
    21
    22 Six containers simulate the managed nodes. Each runs Ubuntu 22.04 with
    23 OpenSSH. The host machine is the Ansible control node.
    24
    25     # Step 1: generate the SSH keypair Ansible uses to authenticate
    26     ssh-keygen -t ed25519 -f infra/redis_cluster_key -N ""
    27
    28     # Step 2: build the base image and start all six containers
    29     cd infra/
    30     podman-compose up -d
    31
    32     # Step 3: confirm all six are running before doing anything else
    33     podman ps
    34
    35     # Step 4: return to the submission root for all redis-tool commands
    36     cd ..
    37
    38 The tool supports both Podman and Docker. Podman is preferred: it is
    39 fully open source under the Apache 2.0 license, runs daemonless, and
    40 requires no root daemon. Docker Engine requires a privileged background
    41 daemon and carries enterprise licensing considerations. If both are
    42 installed, the tool picks Podman.
    43
    44 ### Network layout
    45
    46 Podman runs rootless by default, which means it cannot create routable
    47 network interfaces on the host. The containers live on a private bridge
    48 network (10.10.0.0/24) that the host cannot reach directly. Attempting
    49 to SSH to 10.10.0.11 from the host times out — there is no route to
    50 that subnet from the host's network stack.
    51
    52 The solution is port mapping. Podman forwards localhost ports 2221-2226
    53 into each container's SSH port. Ansible connects to localhost with
    54 different ports per node instead of the container IPs directly. This
    55 is not a workaround — it is the correct pattern for rootless container
    56 environments and mirrors bastion host setups common in production.
    57
    58     Host machine
    59         |
    60         | localhost:2221  -->  redis-node-1 (10.10.0.11) :22
    61         | localhost:2222  -->  redis-node-2 (10.10.0.12) :22
    62         | localhost:2223  -->  redis-node-3 (10.10.0.13) :22
    63         | localhost:2224  -->  redis-node-4 (10.10.0.14) :22
    64         | localhost:2225  -->  redis-node-5 (10.10.0.15) :22
    65         | localhost:2226  -->  redis-node-6 (10.10.0.16) :22
    66         |
    67     Podman bridge: infra_redis-net (10.10.0.0/24)
    68         |
    69         +-- redis-node-1   10.10.0.11   master
    70         +-- redis-node-2   10.10.0.12   master
    71         +-- redis-node-3   10.10.0.13   master
    72         +-- redis-node-4   10.10.0.14   replica -> node-1
    73         +-- redis-node-5   10.10.0.15   replica -> node-2
    74         +-- redis-node-6   10.10.0.16   replica -> node-3
    75
    76 Inside the Podman network, nodes communicate over their 10.10.0.x
    77 addresses directly. Redis cluster gossip, replication, and CLUSTER
    78 FAILOVER all happen over these internal IPs. Only the control plane
    79 (Ansible SSH) uses port mapping.
    80
    81 ### Prerequisites
    82
    83 #### Automated Setup (Recommended)
    84 The project includes a comprehensive dependency installer that handles
    85 environment preparation across Linux, macOS, and WSL.
    86
    87     chmod +x install-dependencies.sh redis-tool
    88     ./install-dependencies.sh
    89
    90 This script detects your OS, installs the appropriate container runtime,
    91 Python, and Ansible, and ensures all paths are correctly configured.
    92
    93 #### Manual Setup
    94 If you prefer manual installation:
    95
    96     Podman (preferred):
    97         Ubuntu/Debian:  sudo apt-get install podman podman-compose
    98         Fedora/RHEL:    sudo dnf install podman podman-compose
    99         Reference:      https://podman.io/docs/installation
   100
   101     Docker (alternative):
   102         Reference:      https://docs.docker.com/engine/install/
   103
   104     Ansible 2.14+:
   105         pip install ansible
   106
   107     Python 3.8+:
   108         Required to run redis-tool itself.
   109
   110 ---
   111
   112 ## Running the tool
   113
   114 Every command runs the prerequisite check first and prints the detected
   115 versions before doing any work. The tool is strictly idempotent: it
   116 verifies existing binary versions and cluster state before execution to
   117 skip redundant downloads, builds, or configurations. Furthermore, every
   118 operation generates a structured JSON log in the logs/ directory, providing
   119 a detailed execution history including timestamps, parameters, and results.
   120
   121 ### Phase 1 -- Provision
   122
   123     ./redis-tool provision --version 7.0.15 --masters 3 --replicas-per-master 1
   124
   125 Installs the exact specified Redis version from source on all six nodes,
   126 configures each for cluster mode, starts Redis, and forms the cluster.
   127
   128 ### Phase 2 -- Seed data
   129
   130     ./redis-tool data seed --keys 1000
   131
   132 Generates 1000 key-value pairs and inserts them into the cluster. Values
   133 are deterministic sha256 hashes of the keys.
   134
   135 ### Phase 2 -- Verify data
   136
   137     ./redis-tool data verify
   138
   139 Reads back all keys from the cluster, recomputes the expected sha256
   140 value, and compares against the actual data.
   141
   142 ### Phase 3 -- Status
   143
   144     ./redis-tool status
   145
   146 Queries the live cluster and prints a readable topology summary including
   147 version, slot ranges, key counts, and memory usage per node.
   148
   149 ### Phase 4 -- Rolling upgrade
   150
   151     ./redis-tool upgrade --target-version 7.2.6 --strategy rolling
   152
   153 Performs a zero-downtime upgrade by upgrading replicas first, then
   154 performing controlled failovers to upgrade masters.
   155
   156 ### Phase 5 -- Rollback
   157
   158     ./redis-tool rollback --target-version 7.0.15
   159
   160 Reverts the cluster to a previous version. This reinstall the specified
   161 version binaries on all nodes while preserving the existing data and
   162 cluster configuration.
   163
   164 ### Phase 6 -- Full-checking verification
   165
   166     ./redis-tool verify --full
   167
   168 Full-checking verification is performed independently across five
   169 distinct health checks. See the verification section below.
   170
   171 ---
   172
   173 ## Rolling upgrade strategy
   174
   175 The requirement is zero client-visible downtime. The cluster must remain
   176 in cluster_state:ok and continue serving reads and writes throughout
   177 the entire upgrade.
   178
   179 ### Pre-flight checks
   180 - `cluster_state:ok` confirmed via `CLUSTER INFO`.
   181 - Data verify runs to establish a baseline.
   182 - Version mismatch confirmed (skips if already on target).
   183
   184 ### Mechanics
   185 1. **Replicas First:** Upgraded while masters stay online. Compile time
   186    is 3-5 minutes per node.
   187 2. **Controlled Failover:** Masters are upgraded by promoting their
   188    already-upgraded replicas. `CLUSTER FAILOVER` ensures no data loss.
   189 3. **Atomic Swaps:** Clients receive `MOVED` redirections during the
   190    brief role swap window, which libraries handle transparently.
   191
   192 ---
   193
   194 ## Full-checking verification
   195
   196     ./redis-tool verify --full
   197
   198 Full-checking is run independently. Each prints its own result so a
   199 partial failure is immediately visible:
   200
   201     [1/5] Data integrity
   202           Reads all seeded keys, recomputes sha256 for each,
   203           compares actual vs expected.
   204
   205     [2/5] Version consistency
   206           Queries all nodes to ensure they report the same version string.
   207
   208     [3/5] Topology health
   209           Verifies all 16384 slots are assigned and every master
   210           has at least one replica.
   211
   212     [4/5] Cluster state
   213           Confirms `cluster_state:ok` from the cluster bus.
   214
   215     [5/5] Replication lag
   216           Checks `master_link_status` on all replicas to ensure
   217           real-time synchronization.
   218
   219 ---
   220
   221 ## Troubleshooting
   222
   223 ### Connectivity Issues
   224 If Ansible cannot connect to nodes:
   225 - **SSH Key Permissions:** `chmod 600 infra/redis_cluster_key`
   226 - **Manual Test:** `ssh -i infra/redis_cluster_key -p 2221 root@localhost`
   227 - **Port Mapping:** Ensure no other services are using ports 2221-2226.
   228
   229 ### Infrastructure Failure
   230 If containers fail to start or behave unexpectedly:
   231 - **Recreate Environment:** `cd infra && podman-compose down && podman-compose up -d --force-recreate`
   232 - **Check Logs:** `podman logs redis-node-1`
   233 - **Check Status:** `podman ps` (All 6 should be "Up")
   234
   235 ### Redis Cluster Issues
   236 If `redis-tool status` shows `cluster_state:fail`:
   237 - **Manual Check:** `redis-cli -p 2221 cluster info` (via port mapping)
   238 - **Node Logs:** Logs are stored on-node at `/var/log/redis/redis.log`.
   239
   240 ---
   241
   242 ## Assumptions and trade-offs
   243
   244 **Source compilation over packages.** The Ubuntu 22.04 apt repositories
   245 do not carry Redis 7.0.15 or 7.2.6 as installable packages. Building
   246 from source is slower but is the only method that guarantees the binary
   247 is exactly what was requested.
   248
   249 **Serial upgrades over parallel.** Upgrading one node at a time is
   250 slower than upgrading multiple nodes in parallel. The trade-off is
   251 correctness: if the cluster enters a degraded state, a serial strategy
   252 catches it immediately.
   253
   254 **No automatic rollback.** The decision was deliberate and conservative.
   255 Automatically rolling back nodes introduces more risk of data format
   256 incompatibilities between versions.
   257
   258 ---
   259
   260 ## Known limitations
   261
   262 **Compile time.** The initial provision and each upgrade node requires
   263 3-5 minutes of compile time. A full six-node upgrade takes 15-20
   264 minutes.
   265
   266 **Internet access required.** Containers must reach download.redis.io
   267 to fetch source tarballs.
   268
   269 **Manual recovery if a container dies mid-upgrade.** If a container is
   270 killed partway through an upgrade, it must be restarted manually:
   271 `podman start <container-name>`.
   272
   273 ---
   274
   275 ## Project structure
   276
   277     submission/
   278     |-- redis-tool                      CLI entrypoint (Python 3)
   279     |-- install-dependencies.sh         Automated dependency installer
   280     |-- ansible/
   281     |   |-- ansible.cfg                 inventory path, SSH key,
   282     |   |                               roles_path, SSH pipelining
   283     |   |-- inventory/
   284     |   |   `-- hosts.ini               six nodes via localhost:2221-2226
   285     |   |-- playbooks/
   286     |   |   |-- provision.yml           Phase 1: install and form cluster
   287     |   |   |-- data_seed.yml           Phase 2: insert 1000 sha256 keys
   288     |   |   |-- data_verify.yml         Phase 2: verify all keys correct
   289     |   |   |-- status.yml              Phase 3: topology and health query
   290     |   |   |-- upgrade.yml             Phase 4: rolling upgrade
   291     |   |   |-- rollback.yml            Phase 5: rollback to previous version
   292     |   |   `-- verify.yml              Phase 6: full-checking verification
   293     |   `-- roles/
   294     |       `-- redis/
   295     |           |-- defaults/main.yml   version, paths, cluster settings
   296     |           |-- handlers/main.yml   restart handler
   297     |           |-- tasks/
   298     |           |   |-- main.yml        imports install, configure, service
   299     |           |   |-- install.yml     download, compile, install binaries
   300     |           |   |-- configure.yml   deploy redis.conf from template
   301     |           |   `-- service.yml     start redis, verify responding
   302     |           `-- templates/
   303     |               |-- redis.conf.j2   cluster-mode configuration
   304     |               `-- redis.service.j2
   305     |-- infra/
   306     |   |-- Containerfile               Ubuntu 22.04 + SSH, no Redis
   307     |   `-- compose.yml                 six nodes, static IPs, port mapping
   308     |-- output/
   309     |   |-- provision_output.txt        actual terminal output
   310     |   |-- data_seed_output.txt        actual terminal output
   311     |   |-- status_output.txt           actual terminal output
   312     |   |-- upgrade_output.txt          actual terminal output
   313     |   `-- verify_output.txt           actual terminal output
   314     |-- logs/                           JSON log per command invocation
   315     `-- README.md

