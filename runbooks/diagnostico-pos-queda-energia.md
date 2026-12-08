# Runbook — Diagnóstico depois da queda de energia (2026-11-27)

**Contexto** (usuário, 2026-11-30): na sexta-feira, 2026-11-27, faltou energia e os 3 servidores foram
desligados. Hoje (segunda, 2026-11-30), o *pod* `vllm-server-8bc76db4-m5l9n` está `Pending`. O
*Deployment* `vllm-server` ([manifesto](../configs/vllm-nemo-gateway.yaml)) pede 3 réplicas, **1 GPU cada**,
com **anti-afinidade obrigatória** (no máximo uma por nó). Então uma réplica só fica `Pending` se **algum
dos 3 nós** não puder recebê-la: o nó não está `Ready`/agendável, não anuncia `nvidia.com/gpu`, ou a GPU
dele já está reservada por outro *pod*.

**Pergunta:** o que impede o agendamento, e o resto do ambiente (GPU Operator, Kong, monitoramento,
*embeddings*, NFS, Calico, MetalLB) voltou inteiro?

**Decisão que destrava:** qual correção aplicar (nenhuma é dada aqui: os dois blocos só leem).

| Bloco | Onde | O que faz | Altera algo? |
|---|---|---|---|
| Q1 | `sabdiia01` (ou 02), bash com `kubectl` | Nós, condições, *taints*, GPU anunciada e reservada, `describe` do *pod* `Pending`, GPU Operator, *pods* fora do normal em todos os *namespaces*, PVC, `LoadBalancer`, eventos | Não |
| Q2 | **cada um dos 3 nós**, bash como `root` | *Boot*, *kernel*, *driver* e módulo NVIDIA, erros Xid, `kubelet`/`containerd`, *swap*, relógio, disco, pesos e imagem no nó, NFS, `bond0`, Ray de volta no *host* | Não |
| U1 | `sabdiia01` (ou 02), bash com `kubectl` | `uncordon` de `sabdiia03` e acompanhamento da 3ª réplica e do Prometheus até ficarem prontos | Sim: 03 volta a receber *pods* |
| Q6 | `sabdiia01`, bash com `kubectl` | Log do Multus de 02, erro completo de *sandbox*, `L2Advertisement` do MetalLB, eventos de anúncio, Kong e Grafana respondem? | Não |
| N1 | `sabdiia01`, bash com `kubectl` | `L2Advertisement` `advert` do MetalLB passa a anunciar em `bond0.500` **e** `bond1.500` | Sim: anúncio dos IPs `.160-.162` |
| M1 | `sabdiia01`, bash com `kubectl` | `cordon` de 02 e apaga os *pods* presos em 02 que não são de *DaemonSet* (fora `vllms`): os controladores os recriam em 01/03 | Sim: 02 deixa de receber *pods* |

**Resultado do Q1/Q2 (2026-11-30 09:23-09:28):** `sabdiia03` está em `cordon` (`SchedulingDisabled`) desde a
manutenção de 2026-11-27 à noite. A queda de energia não deixou dano nos 3 nós. Detalhes em §3 do estudo
(2026-11-30). Correção: Bloco U1.

**Ordem:** Q1 primeiro (a mensagem do agendador diz em que nó olhar); depois Q2 nos 3 nós, mesmo que o
Q1 aponte um só: a queda atingiu todos.

## Expectativa escrita antes

Hipóteses, da mais à menos provável `[hipótese]`:

1. **Um nó não voltou** (`NotReady`, ou com *taint* `node.kubernetes.io/unreachable`/`not-ready`). Com
   a anti-afinidade, a 3ª réplica não tem onde ir. No `describe`: `didn't match pod anti-affinity rules`
   e `untolerated taint`.
2. **O nó voltou, mas não anuncia a GPU** (`nvidia.com/gpu` 0 ou vazio em `allocatable`): o *device
   plugin* do GPU Operator não subiu, ou o *driver* do *host* não carregou. Causa comum depois de um
   desligamento: o *boot* entrou num *kernel* novo (instalado por atualização e nunca usado) sem o módulo
   `nvidia` compilado para ele. No `describe`: `Insufficient nvidia.com/gpu`. No Q2: `uname -r`
   diferente de `6.12.0-207.111.5.6.el9uek` (§2) e `nvidia-smi` falhando.
3. **Um *pod* velho preso** (`Terminating`/`Unknown`) num nó ainda conta a GPU e a anti-afinidade
   daquele nó. No `describe`: `Insufficient nvidia.com/gpu` e/ou anti-afinidade, com o nó `Ready`.
4. **A GPU caiu do barramento** (Xid 79 ou `GPU has fallen off the bus` no `journalctl -k`): só se
   resolve com o nó desligado da tomada, não com *reboot* `[hipótese]`.

O que **não** dá `Pending`: pesos ausentes no `hostPath` (dá `ContainerCreating` com `FailedMount`),
imagem corrompida (`ErrImagePull`), Ray no *host* tomando a GPU (o *pod* agenda e cai por OOM, AC-19).
O Q2 confere os três porque a próxima réplica a subir passa por eles.

**Cole cada bloco inteiro, do `mkdir` até o `tee`.** Os dois só leem. O Q1 aborta sozinho se o `kubectl`
não alcançar a API (em `sabdiia03` falha por OIDC).

## Bloco Q1 — *cluster* (`sabdiia01` ou `sabdiia02`, bash com `kubectl`; só leitura)

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  Q1: cluster depois da queda de energia (só leitura)"
  if ! kubectl get --raw /readyz >/dev/null 2>&1; then
    echo "ABORTA: kubectl sem acesso à API neste nó (03 falha por OIDC); rode em 01 ou 02"
    kubectl get --raw /readyz 2>&1 | head -3
  else
  echo; echo "### 1. nós"
  kubectl get nodes -o wide
  echo; echo "### 1b. condições, taints, cordon"
  kubectl describe nodes | grep -E '^Name:|^Taints:|^ +node\.|^Unschedulable:|^  (Ready|Memory'\
'Pressure|DiskPressure|PIDPressure|NetworkUnavailable) '
  echo; echo "### 2. GPU anunciada (capacity/allocatable) e rótulos do GFD"
  kubectl get nodes -o custom-columns=\
'NODE:.metadata.name,GPU_CAP:.status.capacity.nvidia\.com/gpu,'\
'GPU_ALLOC:.status.allocatable.nvidia\.com/gpu'
  kubectl get nodes -L nvidia.com/gpu.present,nvidia.com/gpu.count,nvidia.com/gpu.product
  echo; echo "### 2b. reservado por nó (Requests Limits)"
  kubectl describe nodes | grep -E '^Name:|^  (cpu|memory|nvidia\.com/gpu) +[0-9]'
  echo; echo "### 2c. pods que pedem GPU"
  kubectl get pods -A -o custom-columns=\
'NS:.metadata.namespace,POD:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase,'\
'GPU:.spec.containers[*].resources.limits.nvidia\.com/gpu' | grep -v '<none>'
  echo; echo "### 3. vllms"
  kubectl -n vllms get deploy,rs -o wide
  kubectl -n vllms get pods -o wide
  kubectl -n vllms rollout status deploy/vllm-server --timeout=5s 2>&1
  echo; echo "### 3b. describe dos pods vllm-server que não estão Running e prontos"
  for P in $(kubectl -n vllms get pods -l app=vllm-server --no-headers \
      | awk '{split($2,r,"/"); if ($3!="Running" || r[1]!=r[2]) print $1}'); do
    echo "--- $P"; kubectl -n vllms describe pod "$P"
  done
  echo; echo "### 3c. réplicas Running: reinícios e últimas linhas do log"
  for P in $(kubectl -n vllms get pods -l app=vllm-server --no-headers \
      | awk '$3=="Running"{print $1}'); do
    echo "--- $P"; kubectl -n vllms logs "$P" --tail=8 2>&1 | cut -c1-200
  done
  echo; echo "### 4. pods fora do normal em todos os namespaces (não Running/pronto, nem Completed)"
  kubectl get pods -A -o wide --no-headers | awk '{split($3,r,"/");
    if ($4!="Completed" && ($4!="Running" || r[1]!=r[2])) print}'
  echo; echo "### 5. GPU Operator"
  kubectl -n gpu-operator get pods -o wide
  for P in $(kubectl -n gpu-operator get pods --no-headers \
      | awk '{split($2,r,"/"); if ($3!="Completed" && ($3!="Running" || r[1]!=r[2])) print $1}'); do
    echo "--- $P (fora do normal)"
    kubectl -n gpu-operator logs "$P" --all-containers --tail=15 2>&1 | cut -c1-200
  done
  echo; echo "### 6. plano de controle e rede"
  kubectl -n kube-system get pods -o wide
  kubectl get pods -A -o wide | grep -iE 'calico|metallb|coredns' | grep -v Running
  echo "(linha acima vazia = Calico, MetalLB e CoreDNS todos Running)"
  echo; echo "### 7. Services LoadBalancer (EXTERNAL-IP <pending> = MetalLB não entregou)"
  kubectl get svc -A | awk 'NR==1 || /LoadBalancer/'
  echo; echo "### 8. PVC e PV"
  kubectl get pvc -A
  kubectl get pv | awk 'NR==1 || $5!="Bound"'
  echo; echo "### 9. eventos Warning (últimos 60)"
  kubectl get events -A --field-selector type=Warning --sort-by=.lastTimestamp \
    | tail -60 | cut -c1-260
  fi
} 2>&1 | tee queda-energia-q1-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco Q2 — cada nó (cada um dos 3 nós, bash como `root`; só leitura)

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  Q2: nó depois da queda de energia (só leitura)"
  [ "$(id -u)" = 0 ] || echo "AVISO: sem root; journal, ctr e ss -p saem incompletos"
  echo; echo "### 1. boot e kernel"
  uptime; who -b
  last -x -F reboot shutdown 2>/dev/null | head -8
  echo "kernel em uso: $(uname -r)   (ficha §2, 2026-10-28: 6.12.0-207.111.5.6.el9uek)"
  echo "kernel padrão do próximo boot: $(grubby --default-kernel 2>&1)"
  echo; echo "### 2. GPU e driver no host"
  nvidia-smi 2>&1 | head -22
  nvidia-smi --query-gpu=name,pci.bus_id,driver_version,persistence_mode,ecc.mode.current \
    --format=csv 2>&1
  nvidia-smi --query-compute-apps=pid,process_name,used_memory --format=csv 2>&1
  lsmod | grep -E '^nvidia' || echo "módulo nvidia NÃO carregado"
  find /lib/modules/$(uname -r) -name 'nvidia*.ko*' 2>/dev/null | head -5
  dkms status 2>&1 | grep -i nvidia || echo "dkms: nada de nvidia (ou dkms ausente)"
  lspci -nn 2>/dev/null | grep -i nvidia || echo "lspci: nenhuma placa NVIDIA visível"
  echo "-- kernel: mensagens NVRM/Xid desde o boot"
  journalctl -k -b --no-pager 2>/dev/null | grep -iE 'NVRM|xid|fallen off' | tail -20
  echo "-- motivo de queda de clock (AC-17)"
  nvidia-smi -q -d PERFORMANCE 2>&1 | grep -A12 -E 'Clocks (Event|Throttle) Reasons' | head -14
  echo; echo "### 3. serviços"
  for S in kubelet containerd nvidia-persistenced chronyd docker podman; do
    printf '%-20s %s\n' "$S" "$(systemctl is-active $S 2>&1) / $(systemctl is-enabled $S 2>&1)"
  done
  echo "-- unidades em falha"
  systemctl --failed --no-pager --no-legend
  echo; echo "### 4. kubelet desde o boot: linhas de erro (klog E....), últimas 40"
  journalctl -u kubelet -b --no-pager 2>/dev/null | grep -E ' E[0-9]{4} ' | tail -40 | cut -c1-260
  echo "-- containerd: error/fatal desde o boot, últimas 15"
  journalctl -u containerd -b --no-pager 2>/dev/null | grep -iE 'level=(error|fatal)' \
    | tail -15 | cut -c1-260
  echo; echo "### 5. swap, relógio, disco, memória"
  echo "swap ativo: $(swapon --show --noheadings | wc -l) dispositivo(s)"; swapon --show
  chronyc tracking 2>&1 | grep -E 'Reference|System time|Leap'
  timedatectl 2>&1 | grep -E 'Local time|synchronized'
  df -h / /home /var/lib/vllm-estudo 2>&1
  free -g
  echo; echo "### 6. pesos do Nemo no hostPath e imagens no containerd"
  H=/var/lib/vllm-estudo/hf-cache/hub/models--mistralai--Mistral-Nemo-Instruct-2407
  ls -ld /var/lib/vllm-estudo/hf-cache 2>&1
  echo "revisão: $(cat $H/refs/main 2>&1)"; du -shL $H/snapshots/* 2>&1
  ctr -n k8s.io images check 2>&1 | grep -E '^REF|vllm-openai|text-embeddings' | cut -c1-200
  echo; echo "### 7. NFS e rede"
  findmnt -t nfs,nfs4 -o TARGET,SOURCE 2>&1 | head -15
  echo "montagens NFS: $(findmnt -t nfs,nfs4 -n | wc -l)"
  grep -E '\snfs4?\s' /etc/fstab || echo "fstab: nenhuma linha nfs"
  ip -br addr show | grep -E '^bond'
  for B in bond0 bond1; do
    [ -r /proc/net/bonding/$B ] && echo "-- $B" && \
      grep -E 'MII Status|Speed|Slave Interface' /proc/net/bonding/$B
  done
  echo; echo "### 8. Ray de volta no host? (AC-19, D-07)"
  pgrep -af 'raylet|gcs_server|ray start|ray::' | grep -v pgrep || echo "nenhum processo ray"
  ss -ltnp 2>/dev/null | grep -E ':(6379|8265|10001)\s' || echo "portas 6379/8265/10001 fechadas"
  for E in docker podman; do
    command -v $E >/dev/null && echo "$E: $($E ps -a --format '{{.Names}} {{.Status}}' 2>&1 \
      | head -5 | tr '\n' ';')"
  done
} 2>&1 | tee queda-energia-q2-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco U1 — `uncordon` de `sabdiia03` (`sabdiia01` ou 02, bash com `kubectl`; altera)

**Por quê.** Q1: `0/3 nodes are available: 1 node(s) were unschedulable, 2 Insufficient nvidia.com/gpu`.
`sabdiia03` está `Ready`, anuncia 1 GPU (`0 0` reservado) e tem a GPU vazia no *host* (0 MiB, nenhum processo).
Ele também tem a imagem `v0.19.1` e os pesos do Nemo na mesma revisão de 01 e 02 (`04d8a905…`, 23 G). O único
impedimento é o `cordon`, posto na manutenção de 2026-11-27 (OL 9.9, *kernel* `208`, *kubelet* `v1.37.3`), que
ninguém desfez. O mesmo `cordon` segura o Prometheus, cujo PV local fica em 03 (`didn't match PersistentVolume's
node affinity`).

**Autorização:** administrador, 2026-11-10 (mudança no ambiente sem restrição). **Antes de rodar, confirme com
ele que a manutenção de 03 terminou.** Os *kubelets* estão em três versões (`v1.37.2` em 01, `v1.37.1` em 02,
`v1.37.3` em 03): pode haver uma atualização em curso, e o próximo passo dela seria drenar 02.

**Desfazer:** `kubectl cordon sabdiia03`. A réplica em 03 continua rodando; para tirá-la, use
`kubectl drain sabdiia03 --ignore-daemonsets --delete-emptydir-data`.

**Expectativa (escrita antes):**
- seção 1: `node/sabdiia03 uncordoned`;
- seção 2: `vllm-server-8bc76db4-m5l9n` agendado em 03 em segundos, pronto em ~4-5 min (como no G3), 3/3, sem reinício;
- seção 3: `nvidia.com/gpu 1 1` em 03, *endpoints* com 3 IPs, os mesmos `args` das outras réplicas (sem
  `--enable-prompt-tokens-details`: o *ReplicaSet* é o mesmo, `8bc76db4`);
- seção 4: Prometheus `2/2 Running` em 03 em poucos minutos; nenhum outro *pod* fora do normal.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  U1: uncordon de sabdiia03 (autorizado: admin, 2026-11-10)"
  if ! kubectl get --raw /readyz >/dev/null 2>&1; then
    echo "ABORTA: kubectl sem acesso à API neste nó (03 falha por OIDC); rode em 01 ou 02"
    kubectl get --raw /readyz 2>&1 | head -3
  elif [ "$(kubectl get node sabdiia03 -o jsonpath='{.spec.unschedulable}')" != "true" ]; then
    echo "ABORTA: sabdiia03 já não está em cordon; nada a fazer"
    kubectl get nodes
  else
  C='N:.metadata.name,NODE:.spec.nodeName,PHASE:.status.phase,'
  C+='READY:.status.containerStatuses[0].ready,RST:.status.containerStatuses[0].restartCount'
  echo "### 0. antes"
  kubectl get nodes -o wide
  kubectl -n vllms get pods -l app=vllm-server -o custom-columns="$C"
  kubectl -n monitoring get pods -o wide | grep -E '^NAME|prometheus-monitoring'
  echo; echo "### 1. uncordon (desfazer: kubectl cordon sabdiia03)"
  kubectl uncordon sabdiia03
  kubectl get node sabdiia03
  echo; echo "### 2. réplicas prontas, a cada 15 s (até 20 min)"
  for i in $(seq 1 80); do
    L=$(kubectl -n vllms get pods -l app=vllm-server --no-headers -o custom-columns="$C")
    PR=$(echo "$L" | awk '$4=="true"' | wc -l)
    echo "$(date +%T)  prontas: $PR/3  em 03: $(echo "$L" | awk '$2=="sabdiia03"' | tr -s ' ')"
    [ "$PR" = 3 ] && break
    echo "$L" | awk '$2=="sabdiia03" && $5>0' | grep -q . && echo "REINÍCIO em 03: pare" && break
    sleep 15
  done
  echo; echo "### 3. depois"
  kubectl -n vllms get pods -l app=vllm-server -o wide
  P3=$(kubectl -n vllms get pods -l app=vllm-server --field-selector=spec.nodeName=sabdiia03 \
    -o name | head -1)
  echo "pod em 03: ${P3:-nenhum}"
  if [ -n "$P3" ]; then
    kubectl -n vllms logs "$P3" --tail=600 2>&1 | grep -E 'non-default args|KV cache|Maximum conc'\
'urrency|Starting vLLM API|Error|error' | tail -12 | cut -c1-260
    kubectl -n vllms describe "$P3" | sed -n '/^Events:/,$p'
  fi
  kubectl describe node sabdiia03 | grep -E '^  (cpu|memory|nvidia\.com/gpu) +[0-9]'
  kubectl -n vllms get endpointslices -l kubernetes.io/service-name=vllm-server
  echo; echo "### 4. Prometheus e pods fora do normal"
  for i in $(seq 1 20); do
    S=$(kubectl -n monitoring get pod prometheus-monitoring-kube-prometheus-prometheus-0 \
      --no-headers 2>&1)
    echo "$(date +%T)  $S" | tr -s ' '
    echo "$S" | grep -q ' 2/2 *Running' && break
    sleep 15
  done
  kubectl get pods -A -o wide --no-headers | awk '{split($3,r,"/");
    if ($4!="Completed" && ($4!="Running" || r[1]!=r[2])) print}'
  echo "(nenhuma linha acima = todos os pods Running e prontos)"
  fi
} 2>&1 | tee queda-energia-u1-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco Q6 — Multus de 02 e MetalLB (`sabdiia01`, bash com `kubectl`; só leitura)

**Contexto (Q1 de 2026-11-30 10:49):** os 3 nós `Ready`, sem `cordon`, todos com OL 9.9, *kernel* `208.112.5.4` e
*kubelet* `v1.37.3`. Em 02, `kube-multus-ds-bj789` em `CrashLoopBackOff` (89 reinícios). Todo *pod* novo em 02 para
em `failed to setup network for sandbox`, e os *pods* de *DaemonSet* do GPU Operator em 02 estão `Unknown`.
Resultado: `GPU_CAP 0` em 02 e a 3ª réplica `Pending` (`3 Insufficient nvidia.com/gpu`). O *embeddings* está preso
em 02, e os *pods* que o `drain` de 01 jogou em 02 também: Kong, Grafana, controlador do MetalLB,
`calico-kube-controllers`, CoreDNS, `metrics-server`, cert-manager e o operador da GPU.

**Expectativa (escrita antes):**
- seção 1: a queda anterior do Multus sem acesso à API (`dial tcp 10.96.0.1:443` ou o IP de um nó, `i/o timeout`/`no route
  to host`) `[hipótese]`: o `kubectl` em 02 também não alcançava a API;
- seção 2: `plugin type="multus" ... failed to ...` com a mesma causa;
- seção 3: `interfaces: [bond0.500]` no `L2Advertisement`. Com a VLAN 500 em `bond1.500` nos nós já mudados, o anúncio
  falha nesses nós (`announceFailed`);
- seção 5: Kong `000` (os dois *pods* em 02) e Grafana `000`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  Q6: multus de 02 e MetalLB (só leitura)"
  if ! kubectl get --raw /readyz >/dev/null 2>&1; then
    echo "ABORTA: kubectl sem acesso à API neste nó"; kubectl get --raw /readyz 2>&1 | head -3
  else
  echo "### 1. multus de 02: estado, queda anterior, eventos"
  M=$(kubectl -n kube-system get pods -o name --field-selector spec.nodeName=sabdiia02 \
    | grep multus | head -1)
  kubectl -n kube-system get "$M" -o wide
  kubectl -n kube-system logs "$M" --previous --tail=40 2>&1 | cut -c1-300
  kubectl -n kube-system describe "$M" | sed -n '/Last State:/,/Restart Count:/p'
  kubectl -n kube-system describe "$M" | sed -n '/^Events:/,$p' | tail -8 | cut -c1-300
  echo; echo "### 2. erro completo de um sandbox em 02 (Grafana)"
  P=$(kubectl -n monitoring get pods -o name --field-selector spec.nodeName=sabdiia02 \
    | grep grafana | head -1)
  kubectl -n monitoring describe "$P" | grep -m2 'FailedCreatePodSandBox' | cut -c1-700
  echo; echo "### 3. MetalLB: pools, anúncios e eventos dos services"
  kubectl -n metallb-system get ipaddresspools,l2advertisements -o yaml \
    | sed -n '/^  spec:/,/^  status:/p' | head -60
  for S in kong/kong-gateway-proxy monitoring/monitoring-grafana; do
    echo "--- $S"
    kubectl -n "${S%/*}" describe svc "${S#*/}" | sed -n '/^Events:/,$p' | tail -5 | cut -c1-250
  done
  echo; echo "### 4. interfaces deste nó ($(hostname -s))"
  ip -br addr show | grep -E '^bond'
  echo; echo "### 5. Kong e Grafana: onde estão e se respondem (a partir deste nó)"
  kubectl -n kong get pods -o wide
  for U in https://192.168.50.161/ http://192.168.50.162/api/health; do
    echo "$U -> $(curl -sk -o /dev/null -m 5 -w '%{http_code}' "$U")"
  done
  fi
} 2>&1 | tee q6-multus-metallb-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco M1 — tirar de 02 os serviços presos (`sabdiia01`, bash com `kubectl`; altera)

**Por quê.** Enquanto o Multus de 02 cair, nenhum *pod* novo sobe em 02, e o Kong, o Grafana e o controlador do
MetalLB ficam fora do ar. Com 02 em `cordon` e os *pods* presos apagados, cada controlador (*Deployment* ou
*StatefulSet*) recria o seu em 01 ou 03. O conserto do Multus em 02 é outra etapa, com o administrador.

**O que não resolve:**
- a 3ª réplica do vLLM continua `Pending`: uma por nó, e a GPU de 02 está fora;
- o *embeddings* continua `Pending`: ele tem `nodeSelector` em 02.
O bloco não toca em `vllms` nem nos *pods* de *DaemonSet* de 02.

**Autorização:** administrador, 2026-11-10 (mudança no ambiente sem restrição). **Avise o administrador antes**:
ele pode estar mexendo em 02 agora.

**Cópia e desfazer:** a seção 0 grava a lista dos *pods* de 02 em `m1-pods-02-<data>.txt`. Apagar um *pod* de
*Deployment* ou *StatefulSet* não tem o que desfazer: o controlador recria. Para desfazer o `cordon`:
`kubectl uncordon sabdiia02`, depois que o Multus de 02 estiver `1/1 Running`.

**Expectativa (escrita antes):**
- seção 2: ~19 `pod "..." deleted`;
- seção 3: em 1-3 min, nenhum *pod* fora do normal, exceto `vllms` e os *DaemonSets* de 02;
- seção 4: Kong e Grafana em 01 ou 03. Grafana `200`. Kong com um código HTTP (`404` na raiz, sem rota) em vez de
  `000`. **Se continuarem `000`**, falta o anúncio do MetalLB (Q6 seção 3): o nome da interface no
  `L2Advertisement`, a corrigir com o administrador.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  M1: cordon de 02 (autorizado: admin, 2026-11-10)"
  M=$(kubectl -n kube-system get pods -o wide --field-selector spec.nodeName=sabdiia02 2>/dev/null \
    | grep multus)
  if ! kubectl get --raw /readyz >/dev/null 2>&1; then
    echo "ABORTA: kubectl sem acesso à API neste nó"; kubectl get --raw /readyz 2>&1 | head -3
  elif echo "$M" | grep -qE ' 1/1 +Running'; then
    echo "ABORTA: multus de 02 está 1/1 Running agora; rode o Q1 de novo antes de mexer"
    echo "$M"
  else
  C='NS:.metadata.namespace,N:.metadata.name,NODE:.spec.nodeName,'
  C+='DONO:.metadata.ownerReferences[0].kind,FASE:.status.phase,'
  C+='PRONTO:.status.containerStatuses[0].ready'
  F='$1!="vllms" && !($4=="DaemonSet" && $3=="sabdiia02") && $5!="Succeeded"'
  F="$F"' && ($5!="Running" || $6!="true")'
  echo "### 0. pods em 02 (cópia)"; echo "$M"
  kubectl get pods -A --field-selector spec.nodeName=sabdiia02 -o custom-columns="$C" \
    | tee m1-pods-02-$(date +%F-%H%M).txt
  echo; echo "### 1. cordon (desfazer: kubectl uncordon sabdiia02)"
  kubectl cordon sabdiia02
  echo; echo "### 2. apaga os presos em 02 que não são DaemonSet (fora vllms)"
  kubectl get pods -A --field-selector spec.nodeName=sabdiia02 -o custom-columns="$C" \
    --no-headers | awk "$F"' {print $1, $2}' \
    | while read NS N; do kubectl -n "$NS" delete pod "$N" --wait=false; done
  echo; echo "### 3. fora do normal (sem vllms e sem DaemonSets de 02), a cada 20 s, até 5 min"
  for i in $(seq 1 15); do
    sleep 20
    L=$(kubectl get pods -A --no-headers -o custom-columns="$C" | awk "$F")
    echo "$(date +%T)  $(echo "$L" | grep -c .) pod(s)"
    [ -z "$L" ] && break
  done
  echo "$L"
  echo; echo "### 4. onde ficaram e se respondem"
  kubectl get pods -A -o wide | grep -E '^NAMESPACE|kong-|grafana|metallb-system +controller|'\
'coredns|calico-kube|metrics-server|cert-manager|gpu-operator-[0-9a-f]+-'
  for U in https://192.168.50.161/ http://192.168.50.162/api/health; do
    echo "$U -> $(curl -sk -o /dev/null -m 5 -w '%{http_code}' "$U")"
  done
  kubectl get nodes
  fi
} 2>&1 | tee m1-cordon-02-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-30 11:05-11:06):** o M1 abortou sozinho. O Multus de 02 tinha sido recriado às ~11:04
(`kube-multus-ds-l5j4q`, `1/1`, 0 reinícios), e os *pods* presos em 02 subiram. O Q6 mostrou outro problema, no Bloco N1.

## Bloco N1 — MetalLB anuncia na VLAN 500 nova (`sabdiia01`, bash com `kubectl`; altera)

**Por quê (Q6, 2026-11-30 11:05).** O `L2Advertisement` `advert` só anuncia em `interfaces: [bond0.500]`. Nos
ajustes de rede, a VLAN 500 (IP do nó) passou a `bond1.500`: em 01 (Q6 seção 4) e em 03 (Q2). O *speaker* então
recusa o anúncio, com `the interfaces specified by LB IP "192.168.50.161" doesn't exist in assigned node "sabdiia02"`
(e o mesmo para `.162` em 03). O `404`/`200` que o Q6 obteve **de dentro de 01** não prova nada para quem está fora:
num nó do *cluster*, o `kube-proxy` atende o IP do *LoadBalancer* localmente, sem ARP. O teste que vale é o externo.

**Rodar só se** o teste externo (PowerShell do notebook, no chat de 2026-11-30) der `000` para `.161` ou `.162`.

**Mudança:** as duas interfaces na lista. Assim o anúncio funciona em qualquer nó, esteja ele na rede antiga ou na
nova, e a mudança não depende de saber o estado de 02. **Avise o administrador:** o `advert` é dele, criado por
`kubectl apply` (anotação `last-applied-configuration`), e reaplicar o arquivo dele desfaz esta mudança.
**Autorização:** administrador, 2026-11-10.

**Cópia e desfazer:** a seção 0 grava `metallb-advert-antes-<data>.yaml`. Para desfazer:
`kubectl -n metallb-system patch l2advertisement advert --type merge -p '{"spec":{"interfaces":["bond0.500"]}}'`.

**Expectativa (escrita antes):** seção 1 com `["bond0.500","bond1.500"]`. Seção 2 com `nodeAssigned` novo e sem
`announceFailed` depois do *patch*, para `.161` e `.162`. Depois, o teste externo com `404` (Kong) e `200` (Grafana).

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  N1: MetalLB 2 interfaces (autorizado: admin, 2026-11-10)"
  if ! kubectl get --raw /readyz >/dev/null 2>&1; then
    echo "ABORTA: kubectl sem acesso à API neste nó"; kubectl get --raw /readyz 2>&1 | head -3
  else
  echo "### 0. cópia"
  kubectl -n metallb-system get l2advertisement advert -o yaml \
    | tee metallb-advert-antes-$(date +%F-%H%M).yaml
  echo; echo "### 1. patch (desfazer: interfaces só [\"bond0.500\"])"
  kubectl -n metallb-system patch l2advertisement advert --type merge \
    -p '{"spec":{"interfaces":["bond0.500","bond1.500"]}}'
  kubectl -n metallb-system get l2advertisement advert -o jsonpath='{.spec.interfaces}'; echo
  echo; echo "### 2. eventos de anúncio, 45 s depois"
  sleep 45
  for S in kong/kong-gateway-proxy monitoring/monitoring-grafana; do
    echo "--- $S"
    kubectl -n "${S%/*}" describe svc "${S#*/}" | sed -n '/^Events:/,$p' | tail -5 | cut -c1-250
  done
  echo; echo "### 3. speakers"
  kubectl -n metallb-system get pods -o wide
  fi
} 2>&1 | tee n1-metallb-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco L1 — os dois alertas `VllmLatenciaAlta` de 2026-11-30 (`sabdiia01`, bash com `kubectl`; só leitura)

**Os alertas** (usuário, 2026-11-30): `p95 = 26.85s` (recebido 09:50, resolvido 09:55) e `p95 = 27.5s` (11:25 → 11:31).
A regra ([configs/d05-alertas.yaml](../configs/d05-alertas.yaml)) dispara com o p95 da latência **de cada chamada**
(`vllm:e2e_request_latency_seconds`) acima de 25 s, somando as 3 réplicas, numa janela de 10 min, sustentado por
10 min. O 25 s da descrição é outra medida: o p95 de uma **pergunta inteira** (2 chamadas) com 32 usuários numa GPU
(AC-31).

**Pergunta:** foi falta de capacidade (fila, poucas réplicas) ou poucas requisições longas, que puxam o p95 com
pouco tráfego?

**Expectativa (escrita antes)** `[hipótese]`:
- **09:40-09:50:** de 09:40 a 09:43 só a réplica de 01 estava pronta, e até 10:13 só 01 e 03. As requisições
  eram poucas, mas com *prompts* longos: às 09:56, uma só requisição ocupava 22,5 % do *KV cache* de 03, ~7.800
  *tokens* (U1). O p95 seria de poucas chamadas longas. Fila (`queue`) perto de 0.
- **11:15-11:25:** a volta do acesso externo (N1, 11:10), com as 3 réplicas desde 11:14. Pode haver mais
  requisições, represadas pelas aplicações. Se a fila (p95 de `queue`) for alta, foi carga; se for ~0 com
  *prefill*/*decode* longos, foram requisições grandes.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{
  echo "== $(hostname -s)  $(date -Is)  L1: alertas de latência de 2026-11-30 (só leitura)"
  IP=$(kubectl -n monitoring get svc monitoring-kube-prometheus-prometheus \
    -o jsonpath='{.spec.clusterIP}')
  U="http://$IP:9090/api/v1/query"
  echo "Prometheus: $U"
  q() { curl -s -m 20 -G "$U" --data-urlencode "query=$2" --data-urlencode "time=$1" \
    | sed 's/^.*"result":\[//' | cut -c1-900; echo; }
  N='{namespace="vllms"}'
  H='vllm:e2e_request_latency_seconds'
  for T in 2026-11-30T12:45:00Z 2026-11-30T12:50:00Z 2026-11-30T14:20:00Z 2026-11-30T14:25:00Z; do
    echo; echo "########## $T (hora local = UTC - 3)"
    echo "-- p95 total (a expressão do alerta)"
    q $T "histogram_quantile(0.95, sum by (le) (rate(${H}_bucket$N[10m])))"
    echo "-- requisições em 10 min, por pod"
    q $T "sum by (pod) (increase(${H}_count$N[10m]))"
    echo "-- p95 por pod"
    q $T "histogram_quantile(0.95, sum by (le, pod) (rate(${H}_bucket$N[10m])))"
    echo "-- tokens de entrada por requisição (média 10 min), por pod"
    q $T "sum by (pod) (increase(vllm:prompt_tokens_total$N[10m])) / sum by (pod) \
(increase(${H}_count$N[10m]))"
    echo "-- tokens gerados por requisição (média 10 min), por pod"
    q $T "sum by (pod) (increase(vllm:generation_tokens_total$N[10m])) / sum by (pod) \
(increase(${H}_count$N[10m]))"
    for F in queue prefill decode; do
      echo "-- p95 de ${F}, por pod"
      q $T "histogram_quantile(0.95, sum by (le, pod) \
(rate(vllm:request_${F}_time_seconds_bucket$N[10m])))"
    done
    echo "-- máx. de requisições simultâneas em 10 min, por pod"
    q $T "max by (pod) (max_over_time(vllm:num_requests_running$N[10m]))"
    echo "-- réplicas com /metrics de pé"
    q $T "count(up$N == 1)"
  done
} 2>&1 | tee l1-alertas-latencia-$(hostname -s)-$(date +%F-%H%M).log
```

## Trazer os logs (notebook, PowerShell)

O Q1 fica no nó onde rodou; o Q2, em cada um dos 3. Um nó sem log só dá erro naquele `scp`.

```powershell
$u = Read-Host "Usuário com que você entra nos servidores"
foreach ($ip in "192.168.50.151", "192.168.50.152", "192.168.50.150") {
  scp "${u}@${ip}:/home/utec/vllm-estudo/queda-energia-*.log" "C:\www\vllm-master\logs-analysis\"
}
```

## O que olhar

| Onde | O que | Leitura |
|---|---|---|
| Q1 §3b, `Events:` do *pod* | `0/3 nodes are available: ...` | É a resposta. Cada termo diz quantos nós caíram em cada motivo; os seguintes desta tabela dizem qual |
| Q1 §1/§1b | nó `NotReady`, *taint* `unreachable`/`not-ready`, `Unschedulable: true` | Hipótese 1. `NotReady`: Q2 §3/§4 daquele nó (`kubelet` parado ou com erro). `Unschedulable: true`: o nó ficou em *cordon* (alguém rodou `kubectl cordon`/`drain` antes de desligar) |
| Q1 §2 | `GPU_ALLOC` 0 ou `<none>` num nó `Ready` | Hipótese 2. Q1 §5 (*device plugin*/*validator* daquele nó) e Q2 §2 (*driver*) |
| Q2 §1/§2 | `uname -r` ≠ `6.12.0-207.111.5.6.el9uek`, `módulo nvidia NÃO carregado`, `find` vazio | *Kernel* novo sem o módulo: o *driver* não existe para ele. Correção: voltar ao *kernel* anterior no GRUB ou compilar o módulo para o novo (o *driver* é `580.173.02`, AC-02) |
| Q1 §2c/§4 | *pod* com GPU em `Terminating`/`Unknown` | Hipótese 3: ele ainda segura a GPU e a anti-afinidade daquele nó |
| Q2 §2 | `fallen off the bus`, Xid 79, `lspci` sem a placa | Hipótese 4: hardware; desligar da tomada e religar o nó |
| Q2 §2 | `--query-compute-apps` com processo e nenhum *pod* do estudo ali | Algo fora do Kubernetes tomou a GPU no *boot* (Ray, AC-19): Q2 §8 |
| Q2 §2 PERFORMANCE | `SW Thermal Slowdown : Active` | Refrigeração não voltou como estava (AC-17): ver o *rack* antes de pôr carga |
| Q2 §3 | `kubelet` ou `containerd` não `active`, ou não `enabled` | Não sobem sozinhos no *boot*: explica `NotReady` |
| Q2 §5 | *swap* ativo | O *kubelet* recusa arrancar com *swap* salvo configuração própria `[não verificado neste cluster]`; confirmar no Q2 §4 |
| Q2 §5 | relógio não sincronizado | Certificados e `etcd` sofrem com relógio errado depois de ficar sem energia (relógio da placa) |
| Q2 §6 | `revisão:` com erro, `du` vazio, imagem `vllm-openai` ausente ou `incomplete` | Não dá `Pending`, mas a réplica cai no passo seguinte (`FailedMount` ou `ErrImagePull`, AC-24) |
| Q2 §7 | `montagens NFS: 0` com linhas `nfs` no `fstab`, *bond* com `MII Status: down` | NFS não montou ou rede incompleta: PVC `hf-cache`, Prometheus e quem usa NFS falham |
| Q1 §4/§7/§8 | Kong, `monitoring`, *embeddings*, MetalLB `<pending>`, PVC não `Bound` | Danos fora do `vllm-server`, a tratar depois da réplica |
