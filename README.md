# eks-on-kind

An EKS-shaped Kubernetes cluster that runs on your laptop with kind.
Same node groups, same AZ labels, same add-on jobs, same access model. No AWS bill.

Use it to see how Kubernetes behaves when things break, before touching a real cluster.

## You need

- Docker (Docker Desktop is fine), about 6 GB RAM free for Docker
- `kind`, `kubectl`, `openssl` (and `helm` if you want the extras)

## Start here: take a zone down

I stopped one zone and expected Kubernetes to move my pod to a healthy one. It stayed `Pending` instead. This walkthrough lets you see the same thing, fix it two ways, and find one more surprise at the end.

It's a simulation: each "zone" is one node, so it shows how the scheduler behaves, not how disks or networking fail in a real AZ outage.

### 1. Build the cluster and deploy the app

```bash
./scripts/up.sh
kubectl apply -f apps/web.yaml
kubectl -n shop rollout status deploy/web
kubectl -n shop get pods -o wide
```

You should see 3 pods, one in each zone:

| Node | Zone |
|---|---|
| `eks-lab-worker` | `eu-north-1a` |
| `eks-lab-worker2` | `eu-north-1b` |
| `eks-lab-worker3` | `eu-north-1c` |

### 2. Take zone 1b down

```bash
docker stop eks-lab-worker2
kubectl get nodes -w
```

The node turns `NotReady` in under a minute. Kubernetes then waits 5 minutes by default before it replaces the pod, in case the node comes back.

```bash
kubectl -n shop get pods -o wide -w
```

After that you'll see one pod stuck in `Terminating` and its replacement stuck in `Pending`, with two healthy nodes free.

### 3. Find out why

```bash
kubectl -n shop describe pod $(kubectl -n shop get pods --field-selector=status.phase=Pending -o name | head -1 | cut -d/ -f2)
```

Read the `FailedScheduling` message under **Events**. Try to explain it before you open the answer.

<details>
<summary>Answer</summary>

The rule in `apps/web.yaml` says no zone may have more than 1 pod more than the emptiest zone (`maxSkew: 1`), and if that can't be met, don't start the pod (`DoNotSchedule`).

The dead zone still counts as a zone with 0 pods. A second pod in 1a or 1c would make the gap 2, so both are refused.

</details>

### 4. Fix it, two ways

Keep the zone down for both.

**Make the rule a preference:**

```bash
kubectl -n shop patch deploy web --type=json -p='[{"op":"replace","path":"/spec/template/spec/topologySpreadConstraints/0/whenUnsatisfiable","value":"ScheduleAnyway"}]'
kubectl -n shop rollout status deploy/web
kubectl -n shop get pods -o wide
```

**Or keep it strict, but leave the dead node out of the count:**

```bash
kubectl -n shop patch deploy web --type=json -p='[{"op":"replace","path":"/spec/template/spec/topologySpreadConstraints/0/whenUnsatisfiable","value":"DoNotSchedule"},{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/nodeTaintsPolicy","value":"Honor"}]'
kubectl -n shop rollout status deploy/web
kubectl -n shop get pods -o wide
```

| Setting | Normal day | Zone goes down |
|---|---|---|
| No rule | Usually spread, not guaranteed | New pod starts |
| `ScheduleAnyway` | You set the preference, still not guaranteed | New pod starts |
| `DoNotSchedule` | Even spread enforced when pods are placed | New pod can get stuck |
| `DoNotSchedule` + `Honor` | Even spread enforced when pods are placed | New pod starts |

### 5. Bring the zone back, and look again

```bash
docker start eks-lab-worker2
kubectl wait --for=condition=Ready node/eks-lab-worker2 --timeout=180s
kubectl -n shop get pods -o wide
```

No pod moves back by itself, because the rule is only checked when a pod is being scheduled. Restart the app to spread the pods again:

```bash
kubectl -n shop rollout restart deploy/web
kubectl -n shop rollout status deploy/web
kubectl -n shop get pods -o wide
```

You may get 1, 1, 1. You may also get 2, 1, 0, like I did, with every zone healthy and the strict rule on. If yours is even, restart it a few more times.

### 6. Why the pods were uneven: the pod template hash

A rollout replaces pods one at a time, so for a few seconds old and new pods run side by side. Both have the label `app: web`, and that's the label the rule counts. **It can't tell old from new.**

Here is what happened in my cluster. I started with one pod in each zone and triggered a rollout:

| | 1a | 1b | 1c |
|---|---|---|---|
| Before the rollout | 1 old | 1 old | 1 old |
| When the last new pod was placed | 1 old | 1 new | 1 new |
| The last new pod goes to 1b | 1 old | **2 new** | 1 new |
| The old pod is removed | **0** | **2** | 1 |

In the third row the gap is only 1, so the rule was happy. But it was counting a pod that was about to leave. Nobody checks the rule again after that.

**What is the pod template hash?** The pod template is the part of a Deployment that describes its pods: the image, the settings, the spread rule. Kubernetes turns it into a short code and adds it to every pod as a label. You can see it in the pod name:

```
web - 5577f678fd - vr9xm
 |        |          |
app  template hash  random ID
```

Change the template and you get a new hash. Keep it the same and you get the same hash. So all the new pods share one hash, and all the old pods share a different one.

See it on your own pods:

```bash
kubectl -n shop get pods -L pod-template-hash
```

**The fix** is to tell the rule to count only pods with the same hash as the pod being placed:

```bash
kubectl -n shop patch deploy web --type=json -p='[{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/matchLabelKeys","value":["pod-template-hash"]}]'
kubectl -n shop rollout status deploy/web
kubectl -n shop get pods -o wide
```

Old pods are now ignored. The first new pod can go anywhere, the second must pick another zone, and the third gets the zone that's left: 1, 1, 1.

### Reset

To go back to the original rule:

```bash
kubectl -n shop delete deploy web
kubectl apply -f apps/web.yaml
```

The outputs from my own run are in [`notes/`](notes/).

## What maps to what

| Real EKS | In this lab | How close? |
|---|---|---|
| Managed control plane | 1 kind control-plane node, tainted | Close. On EKS you can't see it; here you can (good for debugging practice) |
| Managed node group `ng-general` across 3 AZs | 3 workers labelled `eu-north-1a/b/c` | Very close. Same label keys EKS uses |
| Spot node group `ng-spot` | 1 worker, label `capacityType=SPOT` + taint | Close. Nothing really gets interrupted, you do it by hand |
| Node labels (`eks.amazonaws.com/nodegroup`, `topology.kubernetes.io/zone`, `node.kubernetes.io/instance-type`) | Same keys, same values style | Same |
| Service CIDR `10.100.0.0/16` | Same | Same |
| EBS CSI driver + `gp3` StorageClass | local-path provisioner, StorageClass named `gp3`, `WaitForFirstConsumer` | Good. EBS is stuck to one AZ; local-path is stuck to one node. Same scheduling lesson |
| AWS Load Balancer Controller (NLB) | cloud-provider-kind | Good. `type: LoadBalancer` gets a real external IP |
| metrics-server add-on | metrics-server | Same (plus one kind-only flag) |
| Access entries + access policies | Client-cert users + RBAC groups | Same idea. Access policies are just RBAC underneath |
| VPC CNI | kindnet | Different. Pods don't get "VPC IPs" |
| IRSA / Pod Identity, Karpenter, Cluster Autoscaler | Not here | Needs real AWS |

## Open the app

```bash
kubectl -n shop port-forward svc/web 8080:80
```

Then, in another terminal, run `curl http://localhost:8080/hostname`.

## Delete everything

```bash
./scripts/down.sh
```

## Files

```
kind/cluster.yaml             the "eksctl cluster config"
addons/storageclass-gp3.yaml  EBS-style StorageClass
addons/access-entries.yaml    access policies as RBAC
apps/web.yaml                 app: Deployment, NLB Service, PDB, HPA
apps/pvc-demo.yaml            volume stuck to one node/AZ
scripts/up.sh                 create + install add-ons
scripts/create-user.sh        make an "IAM user" with a client cert
scripts/down.sh               delete everything
notes/                        real outputs from my zone outage run
```
