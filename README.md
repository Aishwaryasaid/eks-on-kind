# eks-on-kind

An EKS-shaped Kubernetes cluster that runs on your laptop with kind.
Same node groups, same AZ labels, same add-on jobs, same access model. No AWS bill.

Use it to practise EKS day-2 work (and CKA tasks) before touching a real cluster.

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

<details>
<summary>Why, and how to fix it</summary>

During a rollout, old and new pods both have the label `app: web`, so the rule counts them together. When the old pods are removed, the new ones can be left uneven.

This makes the rule count only pods from the same version:

```bash
kubectl -n shop patch deploy web --type=json -p='[{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/matchLabelKeys","value":["pod-template-hash"]}]'
```

</details>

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

## Using the lab

```bash
./scripts/up.sh
kubectl get nodes -L eks.amazonaws.com/nodegroup,topology.kubernetes.io/zone,eks.amazonaws.com/capacityType
```

Deploy the app:

```bash
kubectl apply -f apps/web.yaml
kubectl -n shop get pods -o wide        # one pod per AZ
kubectl -n shop get svc web -w          # wait for EXTERNAL-IP
curl http://<EXTERNAL-IP>/hostname      # run it a few times, the pod name changes
```

On a Mac, if the external IP doesn't answer, run `docker ps` and look for the `kindccm-...` container: its port is published on `localhost`. Or just use `kubectl -n shop port-forward svc/web 8080:80`.

Stop everything:

```bash
./scripts/down.sh
```

## Exercises

Each one is something that happens on real EKS. Try it before reading the hint.

### 1. Lose an AZ
This is the walkthrough at the top: [take a zone down](#start-here-take-a-zone-down).

### 2. Node group upgrade (cordon and drain)
EKS upgrades a managed node group by draining nodes one by one. Do the same:
```bash
kubectl drain eks-lab-worker --ignore-daemonsets --delete-emptydir-data
```
Then try to drain a second node at the same time. What stops you? (The PDB says `minAvailable: 2`.)
Finish with `kubectl uncordon`.

### 3. Spot nodes
Make the `web` pods also allowed on `ng-spot`. You need two changes: the `nodeSelector` and a toleration for the taint `eks.amazonaws.com/capacityType=SPOT:NoSchedule`.
Then "interrupt" the spot node: `kubectl drain eks-lab-worker4 --ignore-daemonsets`.

### 4. EBS-style volumes stuck to one place
```bash
kubectl apply -f apps/pvc-demo.yaml
kubectl -n shop get pvc data -w
```
- Why was the PVC `Pending` first?
- `kubectl get pv -o yaml | grep -A8 nodeAffinity` shows where the volume lives.
- Delete the pod, cordon that node, and create the pod again. What happens? This is the same thing that happens on EKS when an EBS volume is in `1a` and there's no free node in `1a`.

### 5. Autoscaling
```bash
kubectl top nodes
kubectl -n shop get hpa web
kubectl -n shop run load --image=busybox:1.36 --restart=Never -- \
  sh -c 'while true; do wget -q -O- http://web/hostname >/dev/null; done'
kubectl -n shop get hpa web -w
```
Then make your own HPA with `kubectl autoscale` and check that the target shows `cpu: <x>%`, not millicores.

### 6. Access entries (IAM users)
```bash
./scripts/create-user.sh priya dev-team
./scripts/create-user.sh sam eks-viewers
kubectl --kubeconfig users/priya.kubeconfig auth whoami
kubectl --kubeconfig users/priya.kubeconfig -n shop scale deploy web --replicas=4   # works
kubectl --kubeconfig users/priya.kubeconfig -n kube-system get pods                 # forbidden
kubectl --kubeconfig users/sam.kubeconfig get pods -A                               # works, read-only
kubectl --kubeconfig users/sam.kubeconfig -n shop delete pod --all                  # forbidden
```
Task: make a user `lee` in a new group `log-readers` who can only `get` pods and `pods/log` in `shop`. Write the Role and RoleBinding yourself, then prove it with `auth can-i`.
Task: give a new group `platform` cluster-admin, like `AmazonEKSClusterAdminPolicy`.

### 7. NetworkPolicy
Add a default-deny ingress policy to `shop`. Then allow only the `load` pod to reach `web` on port 8080.
Check: does the LoadBalancer still work? Why not, and what would you allow? (On EKS with the VPC CNI the same question comes up.)

### 8. Break it, then fix it
- `docker exec eks-lab-worker3 systemctl stop kubelet` → node goes `NotReady`. Find out why using only `kubectl` first, then `docker exec ... journalctl -u kubelet`.
- `docker exec eks-lab-control-plane` and break `/etc/kubernetes/manifests/kube-apiserver.yaml` on purpose (wrong etcd port). On EKS AWS fixes this for you; on the CKA you fix it yourself.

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
