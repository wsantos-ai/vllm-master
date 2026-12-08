# Teste: as duas GPUs de `sabdiia01` estão separadas?

Contexto (2026-12-04): `sabdiia01` ganhou uma RTX 2000 Ada (16 GB, CC 8.9) ao lado da V100S. O *device plugin*
`v0.18.1` anunciou as duas como `nvidia.com/gpu: 2`, e a réplica do Nemo caiu na RTX (`CUDA out of memory ... total
capacity of 15.57 GiB`, `CrashLoopBackOff`). Na `v0.18.1` o campo `resources` da configuração, que daria um nome
por modelo, é ignorado de propósito (F-063). 01 está em *cordon* desde 12:50 e a aplicação roda com 2 de 3
réplicas. O administrador disse que "ajustou as GPUs", sem dizer como; este teste descobre o que mudou e prova se o
vLLM passa a receber sempre a V100S.

**Estado ao pausar (2026-12-04 18:10):** S1 e S1b feitas; S2 e S3 dispensadas (o administrador já fez o `uncordon`).
A aplicação está em 3/3, com a réplica de 01 na V100S e o TEI (`cuda-1.10.1`) na RTX, mas 01 ainda anuncia
`nvidia.com/gpu: 2`: um religamento de 01 pode trocar as placas, e a trava do administrador (`exit 1` abaixo de
20.000 MiB) deixa a réplica em *CrashLoop*, sem trocar de GPU. A S4 não rodou: o `kubectl` não alcançou o *cluster*
nas duas tentativas (provável usuário diferente do dos blocos que funcionam `[hipótese]`). Pendente também:
trazer [vllm-nemo-gateway.yaml](../configs/vllm-nemo-gateway.yaml) e [d05-embeddings.yaml](../configs/d05-embeddings.yaml)
para o estado vivo ([S1b](../logs-analysis/s1b-manifestos-vivos-sabdiia01-2026-12-04-1743.log)), e decidir entre DRA e
aceitar o risco com procedimento de recuperação.

| Bloco | Onde | O que faz | Altera? |
|---|---|---|---|
| S1 | `sabdiia01`, bash com `kubectl` | Descobre o que mudou: GPUs no *host*, recursos anunciados, configuração do *device plugin*, DRA, *Deployment* | Não |
| S2 | `sabdiia01`, bash com `kubectl` | Sondas: para cada recurso `nvidia.com/*` de 01, sobe (capacidade + 1) *pods* ao mesmo tempo e registra qual GPU cada um vê | Só *pods* de teste em `vllms`, apagados no fim |
| S3 | `sabdiia01`, bash com `kubectl` | `uncordon` de 01 e acompanha a réplica até pronta, conferindo a GPU | Sim |

**Critério de aprovação:** em 01, o recurso que o `vllm-server` pede (`nvidia.com/gpu`) leva **sempre** à V100S.
A prova não é "a réplica subiu": a alocação pode acertar por sorte, como acertou nas outras vezes. A prova é a S2:
com capacidade 1, a 1ª sonda vê a V100S e a 2ª é recusada (`OutOfnvidia.com/gpu`). Se a capacidade continuar 2,
as duas sondas recebem placas diferentes e o teste **reprova**, mesmo que a réplica suba na V100S.

Trazer os logs (notebook, PowerShell):

```powershell
scp "${u}@192.168.50.151:/home/utec/vllm-estudo/s[123]-gpu-*.log" "C:\www\vllm-master\logs-analysis\"
```

---

## S1 — o que mudou (só leitura)

**Expectativa (escrita antes), por hipótese do que o administrador fez:**

| Hipótese | Onde aparece |
|---|---|
| H1. Tirou a RTX do *host* (física ou desligou do *driver*) | §1: `nvidia-smi -L` com 1 GPU; `lspci` com ou sem `43:00.0` |
| H2. Separou por nome (outra versão do *device plugin*, configuração) | §2: `nvidia.com/gpu: 1` e outro `nvidia.com/<nome>: 1`; §4-5: `config` na `clusterpolicy`, imagem ou *env* novos |
| H3. DRA | §6: `DeviceClass` e `ResourceSlice` com as GPUs de 01; *device plugin* fora de 01 |
| H4. Mudou o modo da RTX (`Prohibited`/`Exclusive_Process`) | §1: coluna `compute_mode` da RTX diferente de `Default`; §2 ainda com `nvidia.com/gpu: 2` |
| H5. Mexeu no `vllm-server` (ex.: 2 GPUs, `CUDA_VISIBLE_DEVICES`) | §7: `generation` acima de 21 dias atrás, `resources`/`env` diferentes de `configs/vllm-nemo-gateway.yaml` |
| H6. Só fez `uncordon` | §2: sem `Unschedulable`; §8: réplica em 01, com a GPU que o sorteio der |

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
(
  echo "== $(hostname -s)  $(date -Is)  S1: o que mudou nas GPUs de 01 (so leitura)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  echo "### 1. GPUs no host"
  lspci -nn | grep -i nvidia
  nvidia-smi -L
  nvidia-smi --query-gpu=index,name,memory.used,memory.total,compute_mode --format=csv
  nvidia-smi --query-compute-apps=pid,process_name,gpu_uuid,used_memory --format=csv
  echo "### 2. no 01: cordon, taints, recursos anunciados e reservados"
  kubectl get node sabdiia01
  kubectl describe node sabdiia01 | grep -E '^Unschedulable|^Taints'
  echo "capacity:    $(kubectl get node sabdiia01 -o jsonpath='{.status.capacity}')"
  echo "allocatable: $(kubectl get node sabdiia01 -o jsonpath='{.status.allocatable}')"
  kubectl describe node sabdiia01 | grep -E '^  nvidia\.com/[a-z0-9.-]+ +[0-9]'
  echo "### 3. rotulos nvidia.com/* de 01 (sem deploy.* e cuda.*)"
  kubectl get node sabdiia01 -o json | grep -E '"nvidia\.com/' | grep -vE 'deploy\.|cuda\.'
  echo "### 4. GPU Operator: devicePlugin da clusterpolicy, helm, configmaps"
  kubectl get clusterpolicy -o jsonpath='{.items[0].spec.devicePlugin}'; echo
  helm history gpu-operator -n gpu-operator | tail -5
  kubectl get cm -n gpu-operator
  CM=$(kubectl get clusterpolicy -o jsonpath='{.items[0].spec.devicePlugin.config.name}')
  [ -n "$CM" ] && kubectl get cm -n gpu-operator "$CM" -o yaml
  echo "### 5. device plugin: containers, imagem, env; pod e log em 01"
  J='{range .spec.template.spec.containers[*]}{.name} {.image}{"\n"}'
  J="$J"'{.env}{"\n"}{end}'
  kubectl get ds -n gpu-operator nvidia-device-plugin-daemonset -o jsonpath="$J"
  for dp in $(kubectl get pods -n gpu-operator -o name \
      --field-selector spec.nodeName=sabdiia01 | grep device-plugin); do
    kubectl get -n gpu-operator "$dp" -o wide
    kubectl logs -n gpu-operator "$dp" -c nvidia-device-plugin --tail=60
  done
  echo "### 6. DRA"
  kubectl get deviceclasses 2>&1
  kubectl get resourceslices -o wide 2>&1
  kubectl get pods -A -o wide | grep -iE 'dra' || echo "nenhum pod com 'dra' no nome"
  echo "### 7. vllms: deployments e pods; resources, env e nodeSelector do vllm-server"
  kubectl get deploy,pods -n vllms -o wide
  J='generation={.metadata.generation}{"\n"}{.spec.template.spec.containers[0].resources}'
  J="$J"'{"\n"}{.spec.template.spec.containers[0].env}{"\n"}{.spec.template.spec.nodeSelector}'
  kubectl get deploy -n vllms vllm-server -o jsonpath="$J"; echo
  echo "### 8. GPU vista por replica em 01 (se houver)"
  for p in $(kubectl get pods -n vllms -l app=vllm-server \
      --field-selector spec.nodeName=sabdiia01 -o name); do
    echo "--- $p"; kubectl exec -n vllms "$p" -- nvidia-smi -L
    kubectl logs -n vllms "$p" --tail=800 | grep -E 'KV cache|out of memory|total capacity'
  done
  echo "### 9. eventos Warning (ultimos 20) em gpu-operator e vllms"
  for ns in gpu-operator vllms; do
    kubectl get events -n "$ns" --field-selector type=Warning \
      --sort-by=.lastTimestamp | tail -20
  done
) 2>&1 | tee s1-gpu-admin-$(hostname -s)-$(date +%F-%H%M).log
```

**Antes de seguir para a S2:** se a §8 mostrar uma réplica do `vllm-server` já rodando em 01 (H6), a S2 aborta
sozinha, porque a sonda disputaria a GPU com ela. Traga o log da S1 primeiro.

---

## S2 — sondas: qual GPU cada recurso entrega

Para cada recurso `nvidia.com/*` anunciado em 01 com valor maior que zero, sobe ao mesmo tempo (valor + 1) *pods*
de sonda com `nodeName: sabdiia01` (o *cordon* não barra *pod* com `nodeName`: o *scheduler* não participa, mas o
*kubelet* aloca a GPU pelo *device plugin* como faria com a réplica). Cada sonda segura a GPU por 60 s e imprime o
que vê, por `nvidia-smi` e pelo PyTorch. A sonda a mais tem de ser recusada pelo *kubelet* (`OutOf<recurso>`).
Imagem: `vllm/vllm-openai:v0.19.1`, já presente em 01 (`imagePullPolicy: Never`).

**Autorização:** administrador, 2026-11-10 (mudança no ambiente sem restrição). Os *pods* levam
`decisao=d-05` e `teste=s2-gpu` e são apagados no fim. **Desfazer:**
`kubectl delete pod -n vllms -l teste=s2-gpu --grace-period=1`.

**Expectativa (escrita antes):**
- aprovado: `nvidia.com/gpu` com capacidade 1; sonda 1 vê `Tesla V100S-PCIE-32GB` (~32 GiB); sonda 2 `Failed`
  com `OutOfnvidia.com/gpu`. Um eventual recurso próprio da RTX entrega só `NVIDIA RTX 2000 Ada Generation`;
- reprovado: `nvidia.com/gpu` com capacidade 2; as sondas 1 e 2 veem placas diferentes; a 3ª é recusada.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
(
  echo "== $(hostname -s)  $(date -Is)  S2: sondas de GPU em 01"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  R=$(kubectl describe node sabdiia01 | grep -E '^  nvidia\.com/[a-z0-9.-]+ +[0-9]')
  echo "reservado em 01:"; echo "$R"
  echo "$R" | awk '$2!="0"' | grep -q . && { echo "ABORTA: ha GPU reservada em 01"; exit 1; }
  A=$(nvidia-smi --query-compute-apps=pid --format=csv,noheader)
  [ -z "$A" ] || { echo "ABORTA: processo na GPU de 01: $A"; exit 1; }
  CAP=$(kubectl get node sabdiia01 -o jsonpath='{.status.capacity}' \
    | grep -oE '"nvidia\.com/[^"]+":"[0-9]+"' | tr -d '"')
  echo "recursos nvidia.com/* em 01: $CAP"
  [ -n "$CAP" ] || { echo "ABORTA: 01 nao anuncia nenhum nvidia.com/*"; exit 1; }
  sonda() {  # $1 nome do pod, $2 recurso
kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: vllms
  labels: {decisao: d-05, teste: s2-gpu}
spec:
  nodeName: sabdiia01
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
  - name: sonda
    image: vllm/vllm-openai:v0.19.1
    imagePullPolicy: Never
    command: ["/bin/bash", "-c"]
    args:
    - |
      nvidia-smi -L || echo "sem nvidia-smi"
      python3 -c "import torch; p=torch.cuda.get_device_properties(0); \
      print('torch:', p.name, round(p.total_memory/2**30, 2), 'GiB')"
      sleep 60
    resources:
      limits: {$2: 1}
EOF
  }
  for par in $CAP; do
    RES=${par%%:*}; N=${par##*:}
    [ "$N" -gt 0 ] || continue
    BASE=s2-$(echo "${RES#nvidia.com/}" | tr -c 'a-z0-9\n' '-')
    echo; echo "### recurso $RES, capacidade $N: $((N+1)) sondas ao mesmo tempo"
    for i in $(seq 1 $((N+1))); do sonda "$BASE-$i" "$RES"; done
    sleep 45
    for i in $(seq 1 $((N+1))); do
      echo "--- $BASE-$i"
      kubectl get pod -n vllms "$BASE-$i" \
        -o jsonpath='{.status.phase} {.status.reason} {.status.message}{"\n"}'
      kubectl logs -n vllms "$BASE-$i" 2>&1 | grep -vE '^\s*$' | head -5
    done
    kubectl delete pod -n vllms -l teste=s2-gpu --grace-period=1
  done
  echo; echo "### depois: nada reservado em 01, nenhuma sonda"
  kubectl describe node sabdiia01 | grep -E '^  nvidia\.com/[a-z0-9.-]+ +[0-9]'
  kubectl get pods -n vllms -l teste=s2-gpu
) 2>&1 | tee s2-gpu-sondas-$(hostname -s)-$(date +%F-%H%M).log
```

---

## S3 — devolver 01 à aplicação (só com a S2 aprovada)

`uncordon` de 01; a réplica `Pending` vai para 01. O bloco acompanha a cada 15 s (até 20 min), confere a GPU dentro
da réplica e a linha de *KV cache* do arranque, e **desfaz sozinho** se a réplica de 01 reiniciar ou ver outra
placa que não a V100S (volta o *cordon* e apaga a réplica de 01; a aplicação fica em 2/3, como antes).

**Autorização:** administrador, 2026-11-10. **Desfazer:** `kubectl cordon sabdiia01` e apagar a réplica de 01.

**Expectativa (escrita antes):** `node/sabdiia01 uncordoned`; réplica agendada em 01 em segundos e pronta em
~4-5 min, sem reinício; dentro dela, `Tesla V100S-PCIE-32GB`; no log, `Available KV cache memory` perto de
`5.27 GiB` e `34,528 tokens`, como em 03 (2026-11-30); `EndpointSlice` com 3 IPs.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
(
  echo "== $(hostname -s)  $(date -Is)  S3: uncordon de 01 e replica na V100S"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  volta() {
    echo "DESFAZ: $1"; kubectl cordon sabdiia01
    kubectl get pods -n vllms -l app=vllm-server --field-selector spec.nodeName=sabdiia01 \
      -o name | xargs -r kubectl delete -n vllms
  }
  echo "### 1. uncordon (desfazer: kubectl cordon sabdiia01)"
  kubectl uncordon sabdiia01
  echo "### 2. replica de 01, a cada 15 s (ate 20 min)"
  OK=0
  for i in $(seq 1 80); do
    P=$(kubectl get pods -n vllms -l app=vllm-server \
      --field-selector spec.nodeName=sabdiia01 -o name | head -1)
    if [ -n "$P" ]; then
      J='{.status.containerStatuses[0].ready} {.status.containerStatuses[0].restartCount}'
      read RD RS <<< "$(kubectl get -n vllms "$P" -o jsonpath="$J")"
      echo "$(date +%T) $P pronto=$RD reinicios=$RS"
      [ "${RS:-0}" -gt 0 ] && { volta "reinicio em 01"; break; }
      G=$(kubectl exec -n vllms "${P#pod/}" -- nvidia-smi -L 2>/dev/null)
      if [ -n "$G" ] && ! echo "$G" | grep -q 'V100S'; then volta "GPU errada: $G"; break; fi
      [ "$RD" = true ] && { OK=1; break; }
    else
      echo "$(date +%T) nenhuma replica em 01 ainda"
    fi
    sleep 15
  done
  echo "### 3. depois (OK=$OK)"
  kubectl get node sabdiia01
  kubectl get pods -n vllms -l app=vllm-server -o wide
  for p in $(kubectl get pods -n vllms -l app=vllm-server \
      --field-selector spec.nodeName=sabdiia01 -o name); do
    kubectl exec -n vllms "$p" -- nvidia-smi -L
    kubectl logs -n vllms "$p" | grep -E 'KV cache|Maximum concurrency|out of memory'
  done
  nvidia-smi --query-compute-apps=pid,process_name,gpu_uuid,used_memory --format=csv
  kubectl get endpointslices -n vllms -l kubernetes.io/service-name=vllm-server
) 2>&1 | tee s3-gpu-uncordon-$(hostname -s)-$(date +%F-%H%M).log
```

---

## S4 — `NVIDIA_VISIBLE_DEVICES` dá GPU sem pedir `nvidia.com/gpu`?

Resultado da S1/S1b (2026-12-04 17:37-17:43): 01 segue com `nvidia.com/gpu: 2`; o administrador fixou o TEI na RTX
por `NVIDIA_VISIBLE_DEVICES=<UUID>` e pôs no `vllm-server` uma trava que faz `exit 1` abaixo de 20.000 MiB. A S4
responde se essa variável vale com o GPU Operator em modo CDI (`DEVICE_LIST_STRATEGY=cdi-annotations,cdi-cri`).

É um *script*, não bloco colado: o bloco dado no chat chegou partido ao servidor (§9, 2026-12-04).
[sh/s4-gpu-env.sh](sh/s4-gpu-env.sh). Levar (notebook, PowerShell) e rodar (`sabdiia01`, bash com `kubectl`):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
scp "C:\www\vllm-master\runbooks\sh\s4-gpu-env.sh" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

```bash
cd /home/utec/vllm-estudo && bash -n s4-gpu-env.sh && \
  ( source ./s4-gpu-env.sh ) 2>&1 | tee s4-gpu-env-$(hostname -s)-$(date +%F-%H%M).log
```

`source` num *subshell*, não `bash s4-gpu-env.sh`: como processo novo, o `kubectl` caiu em `localhost:8080`
(18:02, [log](../logs-analysis/s4-gpu-env-sabdiia01-2026-12-04-1802.log)), porque o que o liga ao *cluster* no
*shell* interativo não passa para ele. O *script* imprime `type kubectl` e `KUBECONFIG` e aborta se não alcançar
o *cluster*.

**Expectativa (escrita antes):** se a variável é ignorada, as duas sondas falham no `nvidia-smi` e não têm
`/dev/nvidia0`/`nvidia1`; se vale, `s4-all` lista as 2 GPUs e `s4-v100s` só a V100S, sem ter pedido GPU (achado de
segurança: qualquer *pod* usa qualquer GPU por fora do *scheduler*, como o Ray no AC-19). §2: o *checkpoint* do
*kubelet* liga o UID do *pod* do TEI a `GPU-5309…` e o do vLLM a `GPU-4f02…` (precisa de `sudo` sem senha).

---

Fechado o teste, o resultado vira achado (nó com GPUs de modelos diferentes) e atualiza §2 do estudo.
