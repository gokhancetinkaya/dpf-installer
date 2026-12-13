# OpenShift DPF installer

Installer for NVIDIA DOCA Platform Framework (DPF) on an existing OpenShift management cluster with NVIDIA BlueField-3 DPUs.

It does not create the management cluster. Point it at a cluster that is already installed, fill in `.env`, and run `make install`. The install is phased and safe to re-run.

`make install` prepares the management cluster, installs the DPF operator and DPU services, and creates a hosted control plane for the DPU cluster. In the default `host-trusted` mode it also installs the OVN-Kubernetes VF resource injector and provisions the first DPU worker nodes as `BareMetalHost`s. In `zero-trust` mode (see below) DPF provisions DPUs directly over Redfish instead, so those two phases are skipped. Both modes finish with the same verification phase: every DPU in phase `Ready`, its hosted-cluster Node Ready, and a stable hosted cluster. Dashboards are a separate step.

Every run also mirrors its full output to a log file under `generated/logs/`: `make install` writes one `install-<timestamp>.log` covering every phase it runs, and each phase or auxiliary target run on its own (`make preflight`, `make verify`, `make external-reboot`, ...) writes its own `<name>-<timestamp>.log`. At the end of a successful `make install` the total wall-clock time and a per-phase timing table are printed (the elapsed time is also printed when a phase fails), so the mirrored log always records both what happened and how long each step took.

## Prerequisites

On the machine that runs the installer:

- `oc`
- Helm 3
- `envsubst` (from gettext)

On the management cluster:

- A bare-metal OpenShift cluster, with the `openshift-machine-api` namespace
- A storage class for hosted etcd (the example uses `lvms-vg1`)
- Hosted control planes available through the multicluster engine (`multiclusterengine/mce`), with the Hypershift component enabled
- The Node Feature Discovery operator already installed
- A virtual IP for the hosted cluster API

You also need:

- A kubeconfig for the management cluster
- A Red Hat pull secret (`openshift-pull-secret.json` from the Red Hat console)
- An SSH public key for the hosted cluster
- BMC address, credentials, boot MAC, and root device for each DPU worker you want this installer to provision

The versions in `.env.example` target OpenShift 4.22 and DPF v30.0.0 GA from the NGC Helm repository (`helm.ngc.nvidia.com/nvidia/doca`), including the `dpu-worker-config` and `dpf-hcp-provisioner` charts from `registry.redhat.io`.

## Configure

```bash
cp .env.example .env
```

Edit `.env`. Use `KEY=value` lines with no inline comments. Paths may be absolute, or relative to this directory.

Set at least:

| Variable | Purpose |
| --- | --- |
| `KUBECONFIG` | Management cluster kubeconfig |
| `OPENSHIFT_PULL_SECRET` | Path to the Red Hat pull secret |
| `SSH_KEY` | Path to the SSH public key |
| `CLUSTER_NAME`, `BASE_DOMAIN` | Used to derive `api.${CLUSTER_NAME}.${BASE_DOMAIN}` when `HOST_CLUSTER_API` is empty |
| `HOSTED_CLUSTER_VIP` | API virtual IP for the hosted cluster |
| `BMC_IP`, `BMC_USER`, `BMC_PASSWORD`, `BOOT_MAC`, `ROOT_DEVICE` | First DPU worker |

Set `WORKER_COUNT=0` to skip BareMetalHost provisioning. For more than one worker, set `WORKER_COUNT` and add `WORKER_2_*`, `WORKER_3_*`, and so on, using the same field names as the first worker.

`.env` is gitignored. It holds pull-secret paths and BMC credentials. Do not commit it.

### Hosted and management OpenShift versions

HyperShift allows the hosted cluster to run a different OpenShift version than the management cluster. `HOSTED_OPENSHIFT_VERSION` in `.env` sets the hosted cluster's version independently of whatever version the management cluster is already running; the installer does not create or upgrade the management cluster.

This bundle (DPF version, BFB/DOCA, the OVN injector chart) has only been tested against specific version pairings. Preflight reads the management cluster's running version and refuses to continue unless the pairing appears in `VERSION_SKEW_MATRIX` in `scripts/lib.sh`:

| Management OpenShift | Tested hosted OpenShift versions |
| --- | --- |
| 4.22 | 4.22 |

To add a tested combination, add a row to `VERSION_SKEW_MATRIX` only after NVIDIA/QE have validated that pairing against this bundle's DPF/BFB/OVN-injector versions, and document it here.

Check that the manifests render and the required values are set:

```bash
make check
```

## Install

```bash
make install
```

That runs preflight through workers. When it finishes, install the dashboards if you want them:

```bash
make observability
make status
```

`make status` prints nodes, DPF pods, DPUs, DPU services, the hosted provisioner, and BareMetalHosts.

### Skipping phases

To test partial flows where not all prerequisites are present, skip one or more phases with
`SKIP_PHASES` (comma-separated, matching the phase names from `make help`):

```bash
make install SKIP_PHASES=preflight
make install SKIP_PHASES=preflight,platform
```

Skipped phases are logged but otherwise left untouched; everything else runs as usual.

Each phase can be run on its own, and each one is safe to re-run:

| Target | What it does |
| --- | --- |
| `make preflight` | Checks tools, kubeconfig, NFD, and Hypershift, resolves every pinned external artifact (Helm charts, container images, the BFB, operator CSVs), reads each DPU's installed ConnectX and eBMC firmware over Redfish to warn before an install that would fail on them (the eBMC must be v26.01+ for the Redfish `HostPrivilegeConfig` mode-switch API), and verifies the OLM catalog serves the operator CSV pins (stops after `WAIT_SHORT` when unreadable under `PREFLIGHT_STRICT_ARTIFACTS=true`, the default; `false` warns and skips); in `zero-trust` mode also validates the Zero Trust configuration |
| `make platform` | Installs dpu-worker-config, cert-manager, MetalLB, OpenShift GitOps, and the maintenance operator; dpu-worker-config is `host-trusted` only (`zero-trust` skips it: no host ever joins the management cluster, so the `worker-dpu` MachineConfigPool would stay empty); dpu-worker-config is `host-trusted` only (`zero-trust` skips it: no host ever joins the management cluster, so the `worker-dpu` MachineConfigPool would stay empty); GitOps, cert-manager, and MetalLB each install exactly their pinned CSV — `GITOPS_OPERATOR_CSV`, `CERT_MANAGER_OPERATOR_CSV`, `METALLB_OPERATOR_CSV` — with Manual InstallPlan approval, so a newer CSV published to a channel mid-install or overnight is never auto-upgraded |
| `make cluster-prep` | Configures NFD and MetalLB, creates the Argo CD instance, and enables global IP forwarding |
| `make dpf` | Installs the DPF operator and applies `DPFOperatorConfig`; enables kube-apiserver bootstrap-token auth for the DPU agents (both modes); in `zero-trust` mode also powers on each server chassis through its BMC, applies the DPU inventory (`DPUDiscovery` or `DPUDevice`/`DPUNode`), and prepares each DPU BMC for host isolation: resets the granular host privilege controls to `Default` and disables host RShim (single-owner with the BMC RShim DPF enables during provisioning), power-cycling the affected chassis so both apply |
| `make dpu-services` | Applies the BFB, flavor, `DPUDeployment`, and HBN, OVN-Kubernetes, and DOCA Telemetry configuration (`host-trusted`), or the BFB, Zero Trust flavor, `DPUDeployment`, and HBN-only dual-VRF chain (`zero-trust`) |
| `make hosted` | Installs the HCP provisioner, creates secrets and the `DPUCluster`, and waits until the provisioner is Ready |
| `make injector` | Installs the OVN-Kubernetes VF resource injector (`host-trusted` only; refuses in `zero-trust`) |
| `make workers` | Restores host access on hardware that last ran Zero Trust — rewriting host RShim and host privilege through each DPU BMC, clearing the ARM-latched `mlxprivhost` restriction over SSH to the DPU OS when `DPU<n>_OOB_IP` is set (the BMC settings and power cycles alone never clear it), and power-cycling each chassis so both take effect — then creates BareMetalHosts, approves CSRs, applies the hosted SCC, verifies each joined DPU no longer enforces the restriction (SSH + one power-cycle recovery when `HT_AUTO_POWER_CYCLE=true`), and waits until the worker is Ready (`host-trusted` only; refuses in `zero-trust`) |
| `make observability` | Enables user-workload monitoring and a DOCA Telemetry dashboard |
| `make external-reboot` | `zero-trust` only: power-cycles the chassis behind any `DPUNode` requesting an external reboot (only the chassis each `DPU<n>_HOST` maps to, or every chassis when no mapping is set) and clears its annotation |
| `make verify` | Waits until every DPU is in phase `Ready`, its hosted-cluster Node (the DPU joins the hosted cluster as a node named after itself in both modes) is Ready, and the hosted cluster is stable. In `zero-trust` mode each configured serial is checked; in `host-trusted` mode every discovered DPU. `make install` runs this in both modes |
| `make reset-dpu-privilege-controls` | `zero-trust` only: re-runs the granular host privilege control reset **and host RShim disable** that `make dpf` performs automatically |
| `make restore-host-trusted-dpus` | `host-trusted` only: turns host access back on after Zero Trust — rewrites host RShim and host privilege through every known DPU BMC, clears the ARM-latched `mlxprivhost` restriction over SSH to each DPU OS (when `DPU<n>_OOB_IP` is set), then power-cycles every chassis so the restored access is actually enforced before provisioning starts |

## Zero Trust mode

`DPF_DEPLOYMENT_MODE` in `.env` selects how DPUs are provisioned:

- `host-trusted` (default): the physical server joins the management cluster
  as an OpenShift node through `BareMetalHost`, and DPF configures the
  embedded DPU through that trusted host OS.
- `zero-trust`: DPF never trusts the host OS. It provisions every DPU
  directly over the DPU's own BMC/Redfish, and the DPU joins the hosted
  cluster using a kube-apiserver bootstrap token instead of a host-signed
  CSR. NVIDIA's Zero Trust documentation also caps `controlPlaneMTU` at
  1500, independent of the 9000 high-speed/data-plane MTU (`NODES_MTU`);
  `ZT_CONTROL_PLANE_MTU` (default `1500`) controls this and must not be
  raised above `1500`. `make install` skips the `injector` and `workers`
  phases in this mode:
  there is no `BareMetalHost` and no OVN-Kubernetes DPU service to inject VF
  resources for. The v1 Zero Trust service chain is HBN-only (dual-VRF BGP
  EVPN over the two uplinks and the host-facing port); it does not deploy
  OVN-Kubernetes or DOCA Telemetry Service.

### Zero Trust DPU BMC prerequisites

Complete these manual steps on every DPU BMC before setting
`DPF_DEPLOYMENT_MODE=zero-trust` and running `make install`:

1. Configure the same `root` password on every DPU BMC. Set
   `ZT_DPU_BMC_ROOT_PASSWORD` to this password in `.env`.
2. Enable and start the `rshim` service on every DPU BMC:

   ```bash
   ssh root@<DPU_BMC_IP>
   systemctl enable rshim
   systemctl start rshim
   systemctl is-enabled rshim
   systemctl is-active rshim
   ```

   The last two commands must report `enabled` and `active`.
3. Verify that the BMC Redfish endpoint is reachable (this prompts for the
   shared `root` password instead of putting it in the shell history):

   ```bash
   curl -k -u root https://<DPU_BMC_IP>/redfish/v1/Systems/Bluefield
   ```

4. Select a DPU inventory mode with `ZT_DPU_DISCOVERY_MODE`:
   - `scanning` (default): set `ZT_DPU_BMC_IP_RANGE_START` and
     `ZT_DPU_BMC_IP_RANGE_END`. DPF scans the inclusive range over Redfish
     and creates the `DPUDevice` and `DPUNode` resources itself. Gaps in the
     range are fine (for example, a range from `.3` through `.8` can contain
     DPUs only at `.3`, `.6`, and `.8`; every address in the range is still
     scanned). `DPU1_BMC_IP` and friends are not needed in this mode, but you
     still set `DPU1_SERIAL` (and `DPU2_SERIAL`, ...) so the installer knows
     which discovered DPUs to wait for.
   - `static`: pair every DPU serial with its BMC address, for example
     `DPU1_SERIAL=mt2437600n0p` and `DPU1_BMC_IP=10.6.136.33`. The installer
     creates a dedicated `DPUDevice` and `DPUNode` for each numbered pair.
     Serials are case-insensitive: they are lower-cased automatically for
     the `DPUDevice`/`DPUNode` names and upper-cased for
     `DPUDevice.spec.serialNumber`. Add `DPU2_SERIAL`/`DPU2_BMC_IP`,
     `DPU3_SERIAL`/`DPU3_BMC_IP`, ... for more DPUs.
   - Optionally, in either mode, set `DPU<n>_HOST` to the chassis (`WORKER`
     index) each DPU is plugged into, for example `DPU1_HOST=1`. The
     power-cycling automation (`make external-reboot`,
     `ZT_AUTO_POWER_CYCLE=true`, and the pre-install host privilege reset)
     then cycles only that chassis; without it, any DPU needing an external
     power cycle cycles every configured chassis.

   To read a DPU's serial number:

   ```bash
   curl -k -u root:'BMC root password' https://<DPU_BMC_IP>/redfish/v1/Systems/Bluefield \
     | jq -r '.SerialNumber'
   ```

5. Confirm the DPU BMC network can reach the address `HOST_CLUSTER_API`
   resolves to. The DPF operator publishes the BFB registry on its own
   NodePort Service and points Redfish at
   `https://<that address>:<allocated NodePort>` itself, so no installer-side
   registry configuration is needed. Set
   `provisioningController.registry.loadBalancerAddress` in the Zero Trust
   `DPFOperatorConfig` only when a real external load balancer is provisioned
   in front of that NodePort.
6. Keep `WORKER_COUNT` and the server BMC address, user, and password set.
   `make dpf` uses that BMC to power on the chassis the DPU is plugged into.
   It does not create a `BareMetalHost`. `BOOT_MAC` and `ROOT_DEVICE` are
   unused in this mode.

### Running Zero Trust

```bash
# in .env:
DPF_DEPLOYMENT_MODE=zero-trust
NODES_MTU=9000   # required in Zero Trust mode
# WORKER_COUNT and BMC_IP/BMC_USER/BMC_PASSWORD stay set. They power the
# server chassis. Zero Trust does not create a BareMetalHost.
# The default DPF_HCP_PROVISIONER_IMAGE_* pair in .env.example selects the
# main build of the provisioner from the operator repository's tenant
# namespace (the DPF team's recommendation): the chart's v4.22 image
# generates a bfcfg whose DPU OS install script waits for a host agent,
# which does not exist in Zero Trust; DPUs then stall in OS Installing
# with "DPU agent not started" (DPU OSInstalled condition, reason
# DPUAgentNotStarted).

make check
make install
```

Some DPU firmware/NVConfig changes only take effect after a full external
power cycle of the chassis, not just a DPU/ARM reboot. When that happens the
DPU sits in the `Rebooting` phase and its `DPUNode` is annotated
`provisioning.dpu.nvidia.com/dpunode-external-reboot-required=true`.

`make install` handles this itself (`ZT_AUTO_POWER_CYCLE=true`, the
default): it watches for any `DPUNode` requesting an external reboot,
power-cycles the chassis over Redfish (the same `WORKER_COUNT`/`BMC_*` used
to power them on initially), waits for the DPU BMCs to answer again, clears
the annotation, and repeats if another round is needed, up to
`WAIT_EXTERNAL_REBOOT` seconds. When a `DPU<n>_HOST` mapping is configured,
only the chassis that DPUNode's DPU is plugged into is power-cycled;
without a mapping every configured chassis is. This is safe to automate in
Zero Trust: the chassis is DPU-only (no BareMetalHost, no workloads), and
the installer already power-cycles it unattended during power-on and the
pre-install rshim/host-privilege restore. Set `ZT_AUTO_POWER_CYCLE=false`
to power-cycle manually instead — `make install` then prints the `oc
annotate dpunode ... dpunode-external-reboot-required-` instructions at the
end instead of waiting. `make external-reboot` runs the same automation by
itself at any time, independent of `ZT_AUTO_POWER_CYCLE`, if you want to
trigger it on demand instead of re-running `make install`.

With `ZT_AUTO_POWER_CYCLE=true`, `make install` finishes by verifying the
end state (`make verify`): it waits up to `DPU_READY_TIMEOUT` seconds for
every configured DPU to reach phase `Ready`, for its hosted-cluster Node
(named after the DPU) to be Ready, and for the hosted cluster to report
stable. With `ZT_AUTO_POWER_CYCLE=false`, run `make verify` by
hand after the manual power cycle and `make external-reboot`. On timeout it
prints each DPU's phase and the conditions that are not `True`.

### Host privilege controls before a Zero Trust install

Zero Trust restricts the host with `mlxprivhost` from the DPU Arm during
provisioning, and DPF enables the DPU BMC's own RShim during the
`Config FW Parameters` phase. RShim has exactly one owner: while host
RShim is in force, the BMC RShim cannot attach, and the DPU stalls there
with `FWConfigured/BMCRShimWaitTimeout`. Hardware that last ran
host-trusted carries `HostRshim Enabled` from its restore, so both layers
have to be undone before a Zero Trust run. A DPU BMC with one of its
eight granular host privilege controls set to `Enabled` also rejects the
host restriction, and the DPU then stalls in the `DPU Config` phase.
Controls stay `Enabled`, and `HostRshim` becomes stale, only when no
install ran after `make restore-host-trusted-dpus`, so this normally
changes nothing.

Where the controls live depends on the DPU BMC firmware generation, and the
installer detects it per BMC: older firmware exposes a
`HostPrivilegeConfig` document (a `PrivilegeSettings` map with a
`PrivilegeMode` preset) under
`/redfish/v1/Chassis/Card1/NetworkAdapters/NvidiaNetworkAdapter/Oem/Nvidia`,
written with `PATCH`; newer firmware exposes
`Connectx/ExternalHostPrivileges` (a map of `HostPrivFwUpdate`,
`HostPrivFlashAccess`, `HostPrivNicReset`, `HostPrivNvGlobal`,
`HostPrivNvHost`, `HostPrivNvInternalCpu`, `HostPrivNvPort`, and
`HostPrivPccUpdate`) under
`/redfish/v1/Systems/Bluefield/Oem/Nvidia`, written by POSTing the
`ExternalHostPrivilege.Set` action. Host RShim is always POST
`HostRshim.Set` on `/redfish/v1/Systems/Bluefield/Oem/Nvidia/Actions`.

`make dpf` checks every known DPU BMC (`DPU<n>_BMC_IP`, or the discovered
`DPUDevice` addresses in scanning mode) at the end of the phase, requests
any control that is `Enabled` be set back to `Default`, requests
`HostRshim Disabled` when it is not, and power-cycles only the chassis
hosting a DPU whose controls are `Enabled` in force or whose `HostRshim`
is not `Disabled` in force (per `DPU<n>_HOST`, or every chassis without a
mapping), then confirms the controls read `Default` and `HostRshim` reads
`Disabled`. Host RShim writes apply only at a chassis power cycle and the
BMC cannot show whether one is pending, so the request is re-sent on every
run until a cycle has applied it. Re-run the whole step by hand with
`make reset-dpu-privilege-controls`. To fix a BMC manually, set every
control to `Default` (older firmware):

```bash
curl -k -u root -X PATCH -H 'Content-Type: application/json' \
  -d '{"PrivilegeSettings":{"FirmwareUpdate":"Default","FlashAccess":"Default","GlobalParametersAccess":"Default","HostParametersAccess":"Default","InternalCPUAccess":"Default","NicReset":"Default","PccUpdate":"Default","PortAccess":"Default","HostPrivilegeLevel":"Privileged","ManagementInterfaceEnabled":true,"PortOwnerEnabled":true,"ReadCountersEnabled":true,"TracerEnabled":true}}' \
  https://<DPU_BMC_IP>/redfish/v1/Chassis/Card1/NetworkAdapters/NvidiaNetworkAdapter/Oem/Nvidia/HostPrivilegeConfig/Settings
```

or, on newer firmware:

```bash
curl -k -u root -X POST -H 'Content-Type: application/json' \
  -d '{"HostPrivFwUpdate":"Default","HostPrivFlashAccess":"Default","HostPrivNicReset":"Default","HostPrivNvGlobal":"Default","HostPrivNvHost":"Default","HostPrivNvInternalCpu":"Default","HostPrivNvPort":"Default","HostPrivPccUpdate":"Default"}' \
  https://<DPU_BMC_IP>/redfish/v1/Systems/Bluefield/Oem/Nvidia/Connectx/ExternalHostPrivileges/Actions/ExternalHostPrivileges.Set
```

then power-cycle the chassis that DPU sits in. To disable host RShim:

```bash
curl -k -u root -X POST -H 'Content-Type: application/json' \
  -d '{"HostRshim":"Disabled"}' \
  https://<DPU_BMC_IP>/redfish/v1/Systems/Bluefield/Oem/Nvidia/Actions/HostRshim.Set
```

and include that chassis in the same power cycle.

### Returning to host-trusted after Zero Trust

Zero Trust disables host RShim through each DPU BMC and restricts the host
with `mlxprivhost`, and a host-trusted install needs the DPU OS installed
from the host over RShim with the host unrestricted. Hardware that last ran
Zero Trust would therefore stall at the DPU OS install in a host-trusted
run.

`make restore-host-trusted-dpus` (run automatically at the start of `make
workers` in host-trusted mode) turns both layers back on: it powers every
chassis on so the DPU BMCs answer, verifies the current state, and unless
every BMC already grants host RShim and host privilege, requests them
through each known DPU BMC. It is a no-op when no DPU BMC addresses are
known (no `DPU<n>_BMC_IP` and no `DPUDevice`s in the cluster). The
`Privileged` preset leaves the granular controls `Enabled` and host RShim
`Enabled`, both of which `make dpf` undoes before the next Zero Trust
install (see above), so switching between the modes in either direction
keeps working.

The BMC layer is only half the story, and the BMC documents only show what
was *requested*. Zero Trust additionally restricts the host with
`mlxprivhost`, run on the DPU's embedded ARM during provisioning. That
restriction is latched in the NIC's persistent configuration: no DPU BMC
privilege setting clears it, and it survives chassis power cycles, DPU
resets through the DPU's own BMC, and even AC removal. Only
`sudo mlxprivhost -d /dev/mst/<pciconf device> p` run **on the DPU OS
itself** (the trusted side) clears it, followed by a chassis power cycle
(graceful shutdown, brief pause, power on) for the cleared configuration
to take effect.

`make workers` automates this. Before creating the BareMetalHost — while
the Zero Trust-era DPU OS, which ships the MFT tools, is still installed —
the restore step runs the un-restrict over SSH as
`core@DPU<n>_OOB_IP` with `SSH_KEY` (the provisioner bakes that key into
every DPU OS ignition), so no extra credentials are needed; set
`DPU<n>_OOB_IP` in `.env` to enable it. The replacement image the
host-trusted flow installs on the DPU has no MFT tools, which is why the
un-restrict must run before the reimage. After provisioning starts, the
wait loop re-reads the enforced level from the host (`mlxprivhost` in the
DMS pod DPF schedules on the worker) and, on a DPU still reading
`RESTRICTED`, retries the SSH un-restrict and power-cycles that worker's
chassis once (`HT_AUTO_POWER_CYCLE`, default `true`; `false` fails with
the manual procedure instead). A DPU that is still restricted after that
fails the install with the complete manual procedure (run `mlxprivhost
... p` on the DPU OS, power-cycle the chassis, re-run `make workers`)
rather than hanging until `DPU_READY_TIMEOUT`. `make preflight`
additionally prints an early warning whenever a reachable DPU BMC still
carries the other mode's configuration.

## Supported DPU hardware

The DPF documentation supports exactly one dual-port BlueField-3 DPU (B3240,
B3220, or B3210) per worker node. Preflight queries each configured worker's
BMC over Redfish and fails before anything is installed when the PCIe
inventory lists more than one BlueField-3 or the network adapter inventory
reports a port count other than two. Hosts whose BMC does not expose these
inventories, or that cannot be reached, fall back to the same check against
DPF discovery in the workers phase.

### DPU NIC firmware check

A BlueField-3 running a ConnectX firmware the mlx5 driver cannot switch to
switchdev mode on fails provisioning during the generic RHCOS boot, with
`mlx5_core ... error -110` in the kernel log, before the bluefield-ocp layer
can update the firmware (NVIDIA-1811; version 32.49.1120 is one such
firmware). Preflight reads every DPU's installed ConnectX firmware version
and warns when it does not match `BFB_NIC_FW`:

- `host-trusted`: through each worker BMC's network adapter inventory
  (`FirmwarePackageVersion` of the BlueField-3 entry).
- `zero-trust` with `ZT_DPU_DISCOVERY_MODE=static`: through each DPU's own
  BMC, `GET /redfish/v1/UpdateService/FirmwareInventory/DPU_NIC`. In
  scanning mode the DPU BMC addresses are not known until discovery runs, so
  there the check runs at the end of the `dpf` phase, once `DPUDiscovery`
  has created the `DPUDevice`s (static mode is re-checked there too, in case
  a DPU was swapped since preflight). The same pass also logs each DPU's
  boot-chain (ATF, BSP, UEFI) and installed OS image versions as an
  informational pre-install audit trail; the BFB re-flashes all of those
  before the DPU boots, so they cannot affect provisioning.

The check is a warning, not a failure: Redfish reports the version but not
whether the driver can switch it to switchdev mode, and the versions known
to differ there (32.49.1014 good, 32.49.1120 bad) share the same
major.minor, so the version alone cannot decide support. On a mismatch,
pre-flash the DPU first (`scripts/dpu-test.sh --reflash`) or correct the
`BFB_NIC_FW` pin if it is stale; leave `BFB_NIC_FW` empty to log the
installed version without comparing it.

## Standalone DPU hardware validation

`scripts/dpu-test.sh` is a self-contained tool for validating BlueField DPUs
on a plain Linux test bench (e.g. a RHEL host installed outside any cluster).
Copy it to the host and run it as root:

```bash
scp scripts/dpu-test.sh root@<host>:
ssh root@<host> ./dpu-test.sh
```

It prints a PASS/FAIL verdict per installed DPU: PCIe presence, NIC firmware
initialization (the `probe ... error -110` signature of a dead DPU), port
count and link status, and the rshim mapping. Plain ConnectX NICs are detected
and skipped. It is non-destructive by default.

With `--reflash` (optionally a BFB path or URL, defaulting to the installer's
BFB) it also streams the BFB to each DPU and judges the hardware from the
boot-chain signatures on the captured console: a completed chain
(BL2 -> UEFI -> eMMC probed -> kernel) passes, `eMMC access fail` or a stalled
chain fails. The OS install itself does not complete without a DPF cfg — the
BFB drops to an emergency shell waiting for ignition — which is expected on a
standalone bench and is not a failure. The console also carries the boot-ROM
SKU lines (part number, DDR size, core count), which the tool prints per DPU.
With `--reflash --force` the push also targets firmware-dead DPUs as an
ARM-side boot-chain test: it cannot revive the NIC firmware, but a full boot
chain on the console isolates the failure to the NIC side, which is exactly
the evidence an RMA case needs.

The tool bootstraps rshim itself: it installs the RHEL `rshim` AppStream
package (which also provides `bfb-install`), pins the rshim-to-PCI mapping in
`/etc/rshim.conf`, and starts the daemon directly — the stock systemd unit
fails under SELinux, so re-run the tool after a host reboot to restart it.

For a failed DPU, the tool's output (plus the `--reflash` console log under
`/tmp/dpu-test-*`) is the evidence for an RMA case.

## Layout

- `manifests/` holds the manifests. Files that contain `${VAR}` are rendered with `envsubst` at apply time.
  `manifests/dpf/zero-trust/` and `manifests/dpu-services/zero-trust/` hold the Zero Trust-only
  manifests; everything else under `manifests/dpf/` and `manifests/dpu-services/` is host-trusted.
- `scripts/` holds one script per phase, plus standalone operations (`external-reboot.sh`, `verify.sh`, `dpu-bmc.sh`). Shared helpers, including the Zero Trust helpers, are in `scripts/lib.sh`.
- `generated/` is gitignored. Rendered manifests, run logs (`generated/logs/`), and other local output go there.

`make render` writes the rendered manifests to `generated/manifests` without applying them.
