# Observabilidade do serviço (D-05, PD-38)

Liga a GPU, o vLLM e o Kong ao Prometheus e ao Grafana que o *cluster* já tem (kube-prometheus-stack, *release*
`monitoring`). **Autorizado pelo administrador em 2026-11-10.** Base: AC-38 (o Prometheus só coleta `ServiceMonitor` e
`PodMonitor` com `release: monitoring`). Nada do administrador é editado: os objetos novos ficam em `vllms`, com
`decisao=d-05`, e saem pelo O-desfazer.

| Bloco | O que faz | Manifesto |
|---|---|---|
| O1 | GPU (DCGM) e vLLM no Prometheus; abre a porta 8000 do vLLM ao *namespace* `monitoring` | [d05-observabilidade.yaml](../configs/d05-observabilidade.yaml) |
| O2 | Kong no Prometheus e *plugin* `prometheus` na rota (por ator, código HTTP, latência) | [d05-observabilidade-kong.yaml](../configs/d05-observabilidade-kong.yaml) |
| O-desfazer | Tira tudo isso | — |

Grafana: `http://192.168.50.162` (`LoadBalancer` do administrador). O que se vê lá não é evidência: a evidência é o log
dos blocos. Painéis ficam para depois do O1, quando os nomes das métricas estiverem no log.

**Disco do Prometheus:** Blocos P0, P1 e P-desfazer, no fim. NFS não é suportado pelo banco do Prometheus [F-051]; o disco é uma pasta local em `sabdiia03`.

## Enviar os manifestos (notebook, PowerShell)

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-observabilidade.yaml" "$c\d05-observabilidade-kong.yaml" `
  "$c\d05-prometheus-disco.yaml" "$c\d05-prometheus-disco-values.yaml" `
  "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

## Bloco O1 — GPU e vLLM no Prometheus (servidor `sabdiia01`, bash)

Cria dois `ServiceMonitor` (`d05-gpu-dcgm`, `d05-vllm`) e a `NetworkPolicy` `d05-vllm-metricas`. Não reinicia nenhum
*pod*, não toca no Kong. Antes, confere se o *chart* `dcgm-exporter` de `default` (AC-38) tem *pods*: um 2º DCGM nas
mesmas GPUs. Se tiver, o bloco segue (só lê o DCGM do GPU Operator) e o log mostra para levar ao administrador.

**Expectativa (escrita antes):** a validação aceita os 3 objetos; em até 2 min aparecem os *jobs* `nvidia-dcgm-exporter`
(3 alvos `up`) e `vllm-server` (3 alvos `up`); `count(DCGM_FI_DEV_GPU_UTIL)` = 3; dezenas de métricas `vllm:`; o *chart*
de `default` sem *pods* `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O1: GPU e vLLM no Prometheus (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=vllms; M=d05-observabilidade.yaml
  [ -f $M ] || { echo "ABORTA: $M ausente; envie os manifestos"; exit 1; }
  sha256sum $M
  echo "### 0. o chart dcgm-exporter de default tem pods?   $(date +%T)"
  helm list -n default 2>&1 | grep -Ei '^NAME|dcgm'
  kubectl get all -n default -l app.kubernetes.io/name=dcgm-exporter -o wide
  for O in servicemonitor/d05-gpu-dcgm servicemonitor/d05-vllm networkpolicy/d05-vllm-metricas; do
    ROT=$(kubectl get $O -n $NS -o jsonpath='{.metadata.labels.decisao}' 2>/dev/null) \
      && [ "$ROT" != d-05 ] && { echo "ABORTA: $O já existe e não é do estudo"; exit 1; }
  done

  echo "### 1. validação no servidor, sem aplicar   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou o manifesto"; exit 1; }

  echo "### 2. aplica   $(date +%T)"
  kubectl apply -f $M
  kubectl get servicemonitor,networkpolicy -n $NS

  echo "### 3. o Prometheus coleta? (espera o job do vLLM, até 5 min)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for i in $(seq 1 20); do   # o operador recarrega um objeto por vez: até 5 min (§9, 2026-11-10)
    kubectl get --raw "$B/targets?state=active" \
      | grep -q '"scrapePool":"serviceMonitor/vllms/d05-vllm/0' && break
    sleep 15; done; echo "esperou $((i*15)) s"
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' \
    | grep -E '"(scrapePool|health)"' | paste - - | grep -E 'd05|dcgm|vllm' | sort | uniq -c
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' | grep '"lastError":"[^"]' \
    | sort | uniq -c | head -5
  kubectl get --raw "${B}/query?query=count(DCGM_FI_DEV_GPU_UTIL)" | tr '{' '\n' | grep value
  echo "--- nomes das métricas do vLLM e da GPU"
  kubectl get --raw "$B/label/__name__/values" | tr ',' '\n' | grep -oE '"(vllm:|DCGM_)[^"]*"'
} 2>&1 | tee d05-o1-$(hostname -s)-$(date +%F-%H%M).log
```

### O1-diag — Por que o vLLM não entrou no Prometheus? (servidor `sabdiia01`, bash; só leitura)

O O1 de 2026-11-10 15:59 ([log](../logs-analysis/d05-o1-sabdiia01-2026-11-10-1559.log)) pôs a GPU no Prometheus (3 alvos
`up`), mas o `d05-vllm` não gerou nenhum alvo nem métrica `vllm:`. Este bloco confere, nesta ordem: se o operador aceitou
o `ServiceMonitor` (estado dele e log do operador), se o *job* está na configuração, se o Prometheus achou os *pods* e
descartou (alvos `dropped`), e as portas do `Service` e das `EndpointSlice` do `vllm-server`.

**Expectativa (escrita antes) `[hipótese]`:** o `Service` vivo tem a porta sem o nome `http`, ou o operador recusou o
`ServiceMonitor`; o log do operador ou o estado do objeto diz qual.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O1-diag: vLLM fora do Prometheus (só leitura)"
  NS=vllms
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  echo "### 1. o ServiceMonitor, com estado"
  kubectl get servicemonitor d05-vllm -n $NS -o yaml
  echo "### 2. o job está na configuração?"
  kubectl get --raw "$B/status/config" | tr '\\' '\n' | grep -o 'job_name: .*d05.*' | sort -u
  echo "### 3. alvos descartados do d05-vllm (quantos e por quê)"
  kubectl get --raw "$B/targets?state=dropped" | tr '{' '\n' | grep -c 'd05-vllm'
  kubectl get --raw "$B/targets?state=dropped" | tr '{' '\n' | grep 'd05-vllm' | head -2 \
    | tr ',' '\n' | grep -E 'service_name|endpointslice_port_name|endpoint_port_name|__address__'
  echo "### 4. portas do Service e das EndpointSlice"
  kubectl get svc vllm-server -n $NS -o jsonpath='{.metadata.labels}{"\n"}{.spec.ports}{"\n"}'
  kubectl get endpointslice -n $NS -l kubernetes.io/service-name=vllm-server \
    -o jsonpath='{range .items[*]}{.metadata.name} {.ports} {.endpoints[*].addresses}{"\n"}{end}'
  echo "### 5. log do operador e do Prometheus (30 min)"
  kubectl logs -n monitoring deploy/monitoring-kube-prometheus-operator --since=30m 2>&1 \
    | grep -iE 'd05|vllms|reject|invalid' | tail -10 | cut -c1-300
  kubectl logs -n monitoring prometheus-monitoring-kube-prometheus-prometheus-0 -c prometheus \
    --since=30m 2>&1 | grep -iE 'error|warn|vllms' | tail -10 | cut -c1-300
} 2>&1 | tee d05-o1-diag-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 16:18, [log](../logs-analysis/d05-o1-diag-sabdiia01-2026-11-10-1618.log)):** o operador aceitou o `d05-vllm`, o *job* está na
configuração, `Service` e `EndpointSlice` têm a porta `http` e os 3 *pods*. O Prometheus começou a descobrir os alvos às
16:01:36, 2 min 14 s depois do `apply` e 14 s depois da conferência do O1: o `sleep 120` foi curto (§9). O diagnóstico não
consultou os alvos ativos; o O1-confere fecha.

### O1-confere — O vLLM está no Prometheus? (servidor `sabdiia01`, bash; só leitura)

**Expectativa (escrita antes):** `serviceMonitor/vllms/d05-vllm/0` com 3 alvos `up`; dezenas de métricas `vllm:`. Se
`down`, o `lastError` diz se é a `NetworkPolicy` (*timeout*) ou o caminho.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O1-confere: vLLM no Prometheus (só leitura)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' \
    | grep -E '"(scrapePool|health)"' | paste - - | grep d05 | sort | uniq -c
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' | grep -E '"(scrapeUrl|lastError)"' \
    | paste - - | grep ':8000/' | cut -c1-250
  echo "--- métricas do vLLM"
  kubectl get --raw "$B/label/__name__/values" | tr ',' '\n' | grep -oE '"vllm:[^"]*"'
} 2>&1 | tee d05-o1-confere-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 16:30, [log](../logs-analysis/d05-o1-confere-sabdiia01-2026-11-10-1630.log)):** 3 alvos `up` do vLLM e 3 da GPU, sem erro; 97 métricas `vllm:` (AC-39).

### O1-limpeza — Remove o `dcgm-exporter` quebrado de `default` (servidor `sabdiia01`, bash)

**Autorizado pelo administrador em 2026-11-10** (liberou o estudo para mexer no ambiente). O *chart*
`dcgm-exporter-2.4.0` (*release* `dcgm-exporter-1793243508`, instalado em 2026-10-29) está em `CrashLoopBackOff` nos 3
nós, ~3.500 reinícios cada, e não serve a nada: o DCGM do GPU Operator já é coletado pelo O1
([log](../logs-analysis/d05-o1-sabdiia01-2026-11-10-1559.log)). O bloco guarda os *values* e o manifesto do *release*,
desinstala e confere que a GPU segue coletada. Desfazer: `kubectl apply -f` no manifesto guardado.

**Resultado (2026-11-10 16:19, [log](../logs-analysis/d05-o1-limpeza-sabdiia01-2026-11-10-1619.log)):** desinstalado (DaemonSet, Service, ServiceAccount, ServiceMonitor); nada sobrou em `default`; GPU segue coletada (`count` = 3). Cópia em `sabdiia01`: `/home/utec/vllm-estudo/dcgm-default-manifest-2026-11-10-1619.yaml`.

**Expectativa (escrita antes):** `helm uninstall` sem erro; nenhum objeto do *release* em `default` (DaemonSet, Service,
ServiceMonitor); `count(DCGM_FI_DEV_GPU_UTIL)` segue 3; os 3 `nvidia-dcgm-exporter` do GPU Operator seguem `Running`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O1-limpeza: remove dcgm-exporter de default"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  R=dcgm-exporter-1793243508; NS=default; TS=$(date +%F-%H%M)
  helm status $R -n $NS >/dev/null 2>&1 || { echo "release $R não existe: nada a fazer"; exit 0; }
  helm list -n $NS | grep -E "^NAME|$R"
  echo "### 1. cópia antes   $(date +%T)"
  helm get values $R -n $NS -o yaml > dcgm-default-values-$TS.yaml
  helm get manifest $R -n $NS > dcgm-default-manifest-$TS.yaml
  wc -l dcgm-default-values-$TS.yaml dcgm-default-manifest-$TS.yaml
  grep -E '^kind:' dcgm-default-manifest-$TS.yaml | sort | uniq -c
  echo "### 2. desinstala   $(date +%T)"
  helm uninstall $R -n $NS --wait --timeout 3m \
    || { echo "FALHOU o uninstall; traga o log"; exit 1; }
  echo "### 3. sobrou algo?   $(date +%T)"
  sleep 15
  kubectl get all,servicemonitor -n $NS -l app.kubernetes.io/instance=$R
  echo "### 4. a GPU segue coletada?   $(date +%T)"
  kubectl get pods -n gpu-operator -l app=nvidia-dcgm-exporter -o wide
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  kubectl get --raw "$B/query?query=count(DCGM_FI_DEV_GPU_UTIL)" | tr '{' '\n' | grep value
} 2>&1 | tee d05-o1-limpeza-$(hostname -s)-$(date +%F-%H%M).log
```

## Bloco O2 — Kong no Prometheus e *plugin* na rota (servidor `sabdiia01`, bash)

Cria o `PodMonitor` `d05-kong` e o `KongPlugin` `d05-prometheus`, e acrescenta o *plugin* à rota (mantém os que já
estão). Vale para todas as aplicações e atores. **Regra do AC-37:** depois deste bloco, rode `teste-kong-ia.js` do
notebook; o caso 4 (*streaming*) tem de dar `OK`. Os casos 2 e 7 falham desde o H-desfazer (sem *guard*, voltam `200`):
isso é esperado. Se o 4 falhar, rode o O-desfazer na hora.

**Expectativa (escrita antes):** validação aceita; rota com `d05-key-auth,d05-rate-limit,d05-prometheus`; *job*
`podMonitor/vllms/d05-kong/0` com 1 alvo `up`; depois da 1ª requisição pela rota, métricas `kong_http_requests_total` e
`kong_request_latency_ms` com `consumer` `[hipótese: nomes não conferidos no código]`; *streaming* OK.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O2: Kong no Prometheus (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=vllms; M=d05-observabilidade-kong.yaml
  [ -f $M ] || { echo "ABORTA: $M ausente; envie os manifestos"; exit 1; }
  sha256sum $M
  for O in podmonitor/d05-kong kongplugin/d05-prometheus; do
    ROT=$(kubectl get $O -n $NS -o jsonpath='{.metadata.labels.decisao}' 2>/dev/null) \
      && [ "$ROT" != d-05 ] && { echo "ABORTA: $O já existe e não é do estudo"; exit 1; }
  done
  ANTES=$(kubectl get ingress vllm-server -n $NS \
    -o jsonpath='{.metadata.annotations.konghq\.com/plugins}')
  echo "plugins na rota antes: $ANTES"
  [ -n "$ANTES" ] || { echo "ABORTA: rota sem anotação; rode antes o G1 e o C"; exit 1; }

  echo "### 1. validação no servidor, sem aplicar   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou o manifesto"; exit 1; }

  echo "### 2. aplica e liga à rota   $(date +%T)"
  kubectl apply -f $M
  case ",$ANTES," in *,d05-prometheus,*) P=$ANTES ;; *) P=$ANTES,d05-prometheus ;; esac
  kubectl annotate ingress vllm-server -n $NS --overwrite konghq.com/plugins=$P

  echo "### 3. o Kong aceitou?   $(date +%T)"
  sleep 20
  kubectl get ingress vllm-server -n $NS \
    -o jsonpath='plugins na rota: {.metadata.annotations.konghq\.com/plugins}{"\n"}'
  kubectl get events -n $NS --sort-by=.lastTimestamp \
    | grep -viE 'pulled|scheduled|created|started|probe' | tail -5 | cut -c1-200
  kubectl logs -n kong deploy/kong-controller --since=2m 2>&1 \
    | grep -iE 'error|prometheus' | tail -5

  echo "### 4. de 01, sem chave: 401 (a rota segue de pé)   $(date +%T)"
  curl -sk -o /dev/null -w 'HTTP %{http_code}\n' --max-time 10 -X POST \
    -H 'Content-Type: application/json' -d '{}' https://192.168.50.161/vllm/v1/chat/completions

  echo "### 5. o Prometheus coleta o Kong? (espera o job, até 5 min)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for i in $(seq 1 20); do   # o operador recarrega um objeto por vez: até 5 min (§9, 2026-11-10)
    kubectl get --raw "$B/targets?state=active" \
      | grep -q '"scrapePool":"podMonitor/vllms/d05-kong/0' && break
    sleep 15; done; echo "esperou $((i*15)) s"
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' \
    | grep -E '"(scrapePool|health)"' | paste - - | grep d05-kong | sort | uniq -c
  echo "--- nomes das métricas do Kong"
  kubectl get --raw "$B/label/__name__/values" | tr ',' '\n' | grep -oE '"kong_[^"]*"'
} 2>&1 | tee d05-o2-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 16:34, [log](../logs-analysis/d05-o2-sabdiia01-2026-11-10-1634.log)):** rota com os 3 *plugins*, `401` sem chave, alvo do Kong `up` em 45 s, 17 métricas `kong_` (`kong_http_requests_total`, `kong_request_latency_ms`, `kong_kong_latency_ms`, `kong_bandwidth_bytes`). Os erros `TLS handshake error from 10.244.182.128` do *controller* começam antes do `apply` (19:34:12 UTC = 16:34:12): não vêm do *plugin*.

Depois, do notebook (Git Bash; o teste já usa a chave do `.env` da aplicação):

```bash
cd /c/www/vllm-app
NODE_TLS_REJECT_UNAUTHORIZED=0 node test/teste-kong-ia.js
```

**Teste (2026-11-10 16:39, [log](../logs-analysis/kong-ia-wsantosdell-2026-11-10-1639.log)):** caso 4 (*streaming*) `OK`, 1º pedaço em 0,064 s (AC-40).

## Bloco O-desfazer — Tira os objetos de observabilidade (servidor `sabdiia01`, bash)

Volta a rota aos *plugins* sem `d05-prometheus` e apaga os 5 objetos. O Prometheus para de coletar em ~2 min.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 O-desfazer"
  NS=vllms
  A=$(kubectl get ingress vllm-server -n $NS \
    -o jsonpath='{.metadata.annotations.konghq\.com/plugins}')
  P=$(echo ",$A," | sed 's/,d05-prometheus,/,/; s/^,//; s/,$//')
  kubectl annotate ingress vllm-server -n $NS --overwrite konghq.com/plugins=$P
  kubectl delete kongplugin d05-prometheus -n $NS --ignore-not-found
  kubectl delete podmonitor d05-kong -n $NS --ignore-not-found
  kubectl delete servicemonitor d05-gpu-dcgm d05-vllm -n $NS --ignore-not-found
  kubectl delete networkpolicy d05-vllm-metricas -n $NS --ignore-not-found
  sleep 20; kubectl get ingress vllm-server -n $NS \
    -o jsonpath='plugins na rota: {.metadata.annotations.konghq\.com/plugins}{"\n"}'
  kubectl get servicemonitor,podmonitor,networkpolicy -n $NS
} 2>&1 | tee d05-o-desfazer-$(hostname -s)-$(date +%F-%H%M).log
```

## Disco local do Prometheus (Blocos P0, P1, P-desfazer)

**Autorizado pelo administrador em 2026-11-10** (liberou o estudo para mexer no ambiente). O banco do Prometheus está em
`emptyDir` e some quando o *pod* reinicia (AC-38); NFS, o único armazenamento do *cluster*, não é suportado pelo
Prometheus [F-051]. Estes blocos dão a ele uma pasta em `/` de `sabdiia03` (534 G livres em 2026-10-28), servida como
`PersistentVolume` `local` [F-052], e pedem o disco pelo Helm, para um `helm upgrade` futuro não desfazer:

- [d05-prometheus-disco.yaml](../configs/d05-prometheus-disco.yaml): `StorageClass` `d05-local-prometheus` e PV
  `d05-prometheus-sabdiia03` (50 Gi, `/var/lib/d05-prometheus`, só em 03, `Retain`);
- [d05-prometheus-disco-values.yaml](../configs/d05-prometheus-disco-values.yaml): `storageSpec` com esse PV e
  `retentionSize: 40GiB` [F-053]; a retenção de 10 dias não muda.

Custos: **o histórico atual (desde o último reinício) se perde**, porque o *pod* do Prometheus é recriado com o disco
novo; e o Prometheus fica **preso a `sabdiia03`**: se 03 cair, ele para até 03 voltar. Grafana e Alertmanager ficam como
estão (os painéis vão em `ConfigMap`, PD-38).

### P0 — Cria a pasta em `sabdiia03` (servidor `sabdiia03`, bash como `root`, depois de `sudo -i`; sem `kubectl`)

O Prometheus roda como usuário 1000, grupo 2000 (padrão do *chart*, [F-053]). Com SELinux ativo, a pasta recebe o tipo
`container_file_t`, ou o contêiner não escreve nela `[hipótese: containerd com SELinux]`.

**Expectativa (escrita antes):** pasta criada, dono `1000:2000`, modo `drwxrwx---`; `/` com mais de 500 G livres.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 P0: pasta do Prometheus"
  [ "$(hostname -s)" = sabdiia03 ] || { echo "ABORTA: este bloco é para sabdiia03"; exit 1; }
  [ "$(id -u)" = 0 ] || { echo "ABORTA: rode como root (sudo -i)"; exit 1; }
  D=/var/lib/d05-prometheus
  [ -d $D ] && echo "AVISO: $D já existe; conteúdo:" && ls -la $D | head
  mkdir -p $D && chown 1000:2000 $D && chmod 0770 $D
  S=$(getenforce 2>/dev/null || echo ausente); echo "SELinux: $S"
  [ "$S" = Enforcing ] || [ "$S" = Permissive ] && chcon -t container_file_t $D
  ls -ldZ $D; df -h /
} 2>&1 | tee d05-p0-$(hostname -s)-$(date +%F-%H%M).log
```

### P1 — PV e `helm upgrade` do *release* `monitoring` (servidor `sabdiia01`, bash)

Mesmo jeito do K2 (`acesso-aplicacoes-d05.md`): mesma versão do *chart*, `--reuse-values`, só os campos do arquivo de
*values*. Antes, guarda os *values* atuais (podem ter a senha do Grafana: o arquivo fica com modo `600`, fora do log) e o
objeto `Prometheus`.

**Expectativa (escrita antes):** *release* `monitoring` revisão 1 → 2; o operador recria o *StatefulSet* do Prometheus
(o `volumeClaimTemplates` de um *StatefulSet* não muda no lugar) `[hipótese]`; PVC
`prometheus-monitoring-kube-prometheus-prometheus-db-prometheus-monitoring-kube-prometheus-prometheus-0` `Bound` ao PV
`d05-prometheus-sabdiia03`; *pod* `2/2` em `sabdiia03` em até 5 min; os mesmos alvos `up` de antes (GPU, vLLM, Kong);
Grafana e Alertmanager sem reinício.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 P1: disco local do Prometheus (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; TS=$(date +%F-%H%M)
  M=d05-prometheus-disco.yaml; V=d05-prometheus-disco-values.yaml
  for F in $M $V; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os manifestos"; exit 1; }; done
  sha256sum $M $V
  CH=$(helm list -n $NS -o json | grep -o '"chart":"kube-prometheus-stack-[0-9.]*"' | cut -d'"' -f4)
  echo "chart: $CH"
  [ "$CH" = kube-prometheus-stack-91.3.0 ] || { echo "ABORTA: chart inesperado"; exit 1; }
  helm history $REL -n $NS | tail -3
  echo "### 1. cópia antes   $(date +%T)"
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  kubectl get prometheus -n $NS -o yaml > monitoring-prometheus-cr-antes-$TS.yaml
  ls -l monitoring-*-antes-$TS.yaml
  kubectl get pods -n $NS -o wide

  echo "### 2. StorageClass e PV   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou o manifesto"; exit 1; }
  kubectl apply -f $M
  kubectl get storageclass d05-local-prometheus; kubectl get pv d05-prometheus-sabdiia03

  echo "### 3. helm upgrade (mesma versão, --reuse-values)   $(date +%T)"
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o helm upgrade; traga o log (desfazer: P-desfazer)"; exit 1; }
  helm history $REL -n $NS | tail -2

  echo "### 4. o Prometheus subiu com o disco?   $(date +%T)"
  for i in $(seq 1 30); do
    kubectl get pvc -n $NS 2>/dev/null | grep -q 'd05-local-prometheus' && break; sleep 10; done
  kubectl rollout status statefulset/prometheus-monitoring-kube-prometheus-prometheus -n $NS \
    --timeout=5m
  kubectl get pvc -n $NS; kubectl get pv d05-prometheus-sabdiia03
  kubectl get pods -n $NS -o wide
  kubectl get prometheus -n $NS -o yaml | grep -E '^    (retention|retentionSize):'
  kubectl get events -n $NS --sort-by=.lastTimestamp | tail -8 | cut -c1-200

  echo "### 5. coleta de volta? (espera os alvos, até 5 min)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for i in $(seq 1 20); do
    kubectl get --raw "$B/targets?state=active" 2>/dev/null | grep -q 'd05-kong' && break
    sleep 15; done; echo "esperou $((i*15)) s"
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' \
    | grep -E '"(scrapePool|health)"' | paste - - | grep d05 | sort | uniq -c
  kubectl get --raw "$B/status/tsdb" | tr ',' '\n' | grep -E 'numSeries|headStats' | head -3
} 2>&1 | tee d05-p1-$(hostname -s)-$(date +%F-%H%M).log
```

Depois, no `sabdiia03` (como `root`), confira que o banco está na pasta: `ls -la /var/lib/d05-prometheus` (espera-se
`prometheus-db/` com `wal/` dentro) `[não executado]`.

**Resultado (2026-11-10):** P0 OK às 16:58 ([log](../logs-analysis/d05-p0-sabdiia03-2026-11-10-1658.log)): pasta
`1000:2000` (o 1000 é o `utec` do *host*), SELinux `Disabled`, `/` com 445 G livres. **P1 falhou às 17:01**
([log](../logs-analysis/d05-p1-sabdiia01-2026-11-10-1701.log)): `StorageClass` e PV criados (PV `Available`), mas o
`helm upgrade` parou em `conflict with "Freelens" using v1: .spec.type` no `Service` `monitoring-grafana`. O
`LoadBalancer` do Grafana (`192.168.50.162`) foi posto à mão pelo Freelens, não pelo Helm: os *values* do *release* têm
5 bytes (`null` `[hipótese]`, *chart* com os padrões, `ClusterIP`). O Helm aplica pelo servidor (*server-side apply*) e
recusa mudar um campo de outro dono. Forçar voltaria o Grafana a `ClusterIP` e tiraria o IP externo.

### P1-diag — Estado do *release* e o que foi editado à mão (servidor `sabdiia01`, bash; só leitura)

Confere: versão do Helm e as opções de conflito do `upgrade`; se a falha deixou revisão nova e se o objeto `Prometheus`
mudou; a diferença entre o manifesto do Helm (revisão 1) e o que está no *cluster* (`kubectl diff`), que mostra toda
edição feita fora do Helm; os donos dos campos do `Service` do Grafana; e o padrão do `service` no *subchart* do Grafana.

**Expectativa (escrita antes) `[hipótese]`:** Helm 4; revisão 2 `failed`; objeto `Prometheus` sem `storage`; a única
diferença relevante é `type: LoadBalancer` no `Service` do Grafana; padrão do *subchart* `service.type: ClusterIP`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 P1-diag: release monitoring (só leitura)"
  NS=monitoring; REL=monitoring
  echo "### 1. Helm e opções de conflito"
  helm version --short
  helm upgrade --help | grep -iE 'server-side|force|conflict' | cut -c1-160
  echo "### 2. revisões, objeto Prometheus, pods, PV"
  helm history $REL -n $NS | tail -3
  kubectl get prometheus -n $NS -o yaml | grep -E '^    (retention|retentionSize|storage):' -A3
  kubectl get pods -n $NS -o wide | cut -c1-120
  kubectl get pv d05-prometheus-sabdiia03
  echo "### 3. o que difere do manifesto do Helm (revisão 1): edições fora do Helm"
  helm get manifest $REL -n $NS --revision 1 > monitoring-manifest-rev1.yaml
  kubectl diff -f monitoring-manifest-rev1.yaml 2>&1 | grep -E '^(diff|[-+] )' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp|^\+\+\+|^---' | head -80
  echo "### 4. donos dos campos do Service do Grafana"
  kubectl get svc monitoring-grafana -n $NS --show-managed-fields -o yaml \
    | grep -E 'manager:|operation:|f:type|f:loadBalancer|f:ports|f:annotations' | head -30
  echo "### 5. padrão do service no subchart do Grafana (91.3.0)"
  T=$(mktemp -d); REPO=https://prometheus-community.github.io/helm-charts
  helm pull kube-prometheus-stack --repo $REPO --version 91.3.0 --untar -d $T >/dev/null
  grep -n -A6 '^service:' $T/kube-prometheus-stack/charts/grafana/values.yaml | head -12
  grep -n '^version:' $T/kube-prometheus-stack/charts/grafana/Chart.yaml; rm -rf $T
} 2>&1 | tee d05-p1-diag-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 17:07, [log](../logs-analysis/d05-p1-diag-sabdiia01-2026-11-10-1707.log)):** Helm `v4.1.1`.
**A revisão 2 ficou `failed`, mas o upgrade aplicou o resto antes de parar** (AC-41): o objeto `Prometheus` já tem
`retentionSize: 40GiB` e o `storage`, o *pod* do Prometheus foi recriado (~17:03) com o PV `Bound`, e o Grafana também
(~17:01, agora em `sabdiia02`), porque o *checksum* do secret no *Deployment* mudou. A única edição fora do Helm é o
`type: LoadBalancer` do `Service` do Grafana (dono `Freelens`, `Update`). Padrão do *subchart* `grafana` `13.2.4`:
`service.type: ClusterIP`. A senha do Grafana vem do secret existente, se houver (`lookup`), senão é gerada ao acaso
(`randAlphaNum 40`, *template* `grafana.password` do *chart* `grafana-13.2.4` [F-054]).

### P1b — Completa o *upgrade* com o `LoadBalancer` do Grafana no Helm (servidor `sabdiia01`, bash)

Os *values* passam a declarar `grafana.service.type: LoadBalancer`, o mesmo valor que já está no *cluster*: o Helm não
muda o campo e não há conflito `[hipótese: server-side apply só acusa conflito quando o valor muda]`. O bloco mostra antes
quando o secret do Grafana foi gravado (sem o conteúdo), para saber se a senha mudou às 17:01.

**Expectativa (escrita antes):** revisão 3 `deployed`; o `Service` do Grafana segue `LoadBalancer` `192.168.50.162`;
Prometheus e Grafana **sem** novo reinício (`AGE` maior que antes); PVC `Bound`; alvos `d05-*` `up`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 P1b: upgrade com o LoadBalancer do Grafana"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-prometheus-disco-values.yaml
  [ -f $V ] || { echo "ABORTA: $V ausente; envie os manifestos"; exit 1; }
  sha256sum $V
  grep -q 'type: LoadBalancer' $V || { echo "ABORTA: $V antigo; envie o novo"; exit 1; }
  echo "### 1. antes: secret do Grafana (quem gravou e quando, sem o conteúdo), pods, serviço"
  kubectl get secret monitoring-grafana -n $NS -o \
    jsonpath='{range .metadata.managedFields[*]}{.manager} {.operation} {.time}{"\n"}{end}'
  kubectl get pods -n $NS -o wide | cut -c1-120
  kubectl get svc monitoring-grafana -n $NS
  echo "### 2. helm upgrade   $(date +%T)"
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o helm upgrade; traga o log"; exit 1; }
  helm history $REL -n $NS | tail -3 | cut -c1-120
  echo "### 3. depois   $(date +%T)"
  sleep 20
  kubectl get pods -n $NS -o wide | cut -c1-120
  kubectl get svc monitoring-grafana -n $NS
  kubectl get pvc -n $NS
  kubectl get secret monitoring-grafana -n $NS -o \
    jsonpath='{range .metadata.managedFields[*]}{.manager} {.operation} {.time}{"\n"}{end}'
  echo "### 4. coleta e banco   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  kubectl get --raw "$B/targets?state=active" | tr ',' '\n' \
    | grep -E '"(scrapePool|health)"' | paste - - | grep d05 | sort | uniq -c
  for Q in prometheus_tsdb_head_series prometheus_tsdb_wal_storage_size_bytes; do
    echo "$Q: $(kubectl get --raw "$B/query?query=$Q" | grep -oE '"[0-9.e+]+"\]' | head -1)"
  done
} 2>&1 | tee d05-p1b-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 17:13, [log](../logs-analysis/d05-p1b-sabdiia01-2026-11-10-1713.log)):** revisão 3 `deployed`, sem conflito; Grafana segue em `192.168.50.162`; nenhum *pod* reiniciou; PVC `Bound`; alvos `d05-*` `up`; secret do Grafana gravado só em 2026-09-14 (a senha não mudou). Disco resolvido.

Se a senha do Grafana parar de funcionar, o secret foi regravado às 17:01 e o banco do Grafana, sem disco, começou do
zero com ela. Quem tem acesso lê a senha nova direto no servidor, **fora de qualquer log**:
`kubectl get secret monitoring-grafana -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d; echo`.

### P-desfazer — Volta o Prometheus ao `emptyDir` (servidor `sabdiia01`, bash)

`helm rollback` para a revisão anterior ao P1 e apaga PVC, PV e `StorageClass`. Os dados ficam em
`/var/lib/d05-prometheus` de 03 (`Retain`); apague à mão se não forem servir.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 P-desfazer"
  NS=monitoring; REL=monitoring
  helm history $REL -n $NS | tail -3
  ULT=$(helm history $REL -n $NS -o json | grep -o '"revision":[0-9]*' | tail -1 | cut -d: -f2)
  ANT=$((ULT - 1))
  echo "rollback para a revisão $ANT"
  helm rollback $REL $ANT -n $NS --wait --timeout 10m || { echo "FALHOU o rollback"; exit 1; }
  kubectl rollout status statefulset/prometheus-monitoring-kube-prometheus-prometheus -n $NS \
    --timeout=5m
  kubectl get pvc -n $NS -o name | grep prometheus-db | xargs -r kubectl delete -n $NS
  kubectl delete pv d05-prometheus-sabdiia03 --ignore-not-found
  kubectl delete storageclass d05-local-prometheus --ignore-not-found
  kubectl get pods,pvc -n $NS -o wide
} 2>&1 | tee d05-p-desfazer-$(hostname -s)-$(date +%F-%H%M).log
```

## Painéis do Grafana (Bloco G, G-desfazer)

Dois painéis em JSON versionado, em [configs/grafana/](../configs/grafana/):

| Arquivo | Painel no Grafana | O que mostra |
|---|---|---|
| `d05-painel-vllm-gpu.json` | **vLLM e GPU** | por réplica: rodando e na fila, *KV cache*, preempções, TTFT e ITL (p50/p95), fila/*prefill*/*decode* (p95), *tokens*/s, concluídas/min, *prefix cache*; por nó: *clock*, temperatura, potência, uso, *tensor cores*, memória |
| `d05-painel-kong.json` | **vLLM Route** | requisições/min por código HTTP e por ator, erros por ator, latência p95 (total, vLLM, Kong), banda por ator |

Nomes de métricas tirados dos logs (AC-39, AC-40) e do código do Kong 3.9.0 [F-049]: `kong_http_requests_total` e
`kong_bandwidth_bytes` têm o rótulo `consumer`; os histogramas de latência, não (latência só por rota). Cada arquivo vira
um `ConfigMap` em `vllms` com o rótulo `grafana_dashboard: "1"`, que o *sidecar* do Grafana procura em todos os
*namespaces* (`searchNamespace: ALL`, *chart* 91.3.0 [F-053]); a fonte de dados é escolhida no topo do painel (padrão
`Prometheus`, `uid: prometheus`). **Editar no Grafana não persiste** (`allowUiUpdates: false` [F-053], e o Grafana está
sem disco): mude o JSON no repositório e rode o G de novo.

Envie os arquivos (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$g = "C:\www\vllm-master\configs\grafana"
scp "$g\d05-painel-vllm-gpu.json" "$g\d05-painel-kong.json" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

### Bloco G — Aplica os painéis e confere cada consulta (servidor `sabdiia01`, bash)

**Expectativa (escrita antes):** dois `ConfigMap` `d05-painel-*` criados; o *sidecar* registra os dois arquivos em até
1 min; cada uma das 30 consultas devolve ao menos 1 série, menos as que dependem de tráfego desde 17:03 (reinício do
Prometheus): `histogram_quantile` sem requisição na janela devolve série com `NaN`, que conta como série.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 G: painéis do Grafana (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=vllms
  command -v python3 >/dev/null || { echo "ABORTA: sem python3"; exit 1; }
  for N in vllm-gpu kong; do
    F=d05-painel-$N.json
    [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }
    python3 -m json.tool $F >/dev/null || { echo "ABORTA: $F não é JSON válido"; exit 1; }
    sha256sum $F
  done

  echo "### 1. ConfigMaps   $(date +%T)"
  for N in vllm-gpu kong; do
    kubectl create configmap d05-painel-$N -n $NS --from-file=d05-painel-$N.json \
      --dry-run=client -o yaml \
      | kubectl label --local -f - grafana_dashboard=1 decisao=d-05 -o yaml \
      | kubectl apply --server-side --field-manager=d05 -f -
  done
  kubectl get configmap -n $NS -l grafana_dashboard=1 --show-labels

  echo "### 2. cada consulta no Prometheus (nº de séries | consulta)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for N in vllm-gpu kong; do
    python3 -c 'import json,sys,urllib.parse as u
for p in json.load(open(sys.argv[1]))["panels"]:
    for t in p.get("targets", []): print(u.quote(t["expr"], safe=""))' d05-painel-$N.json
  done | while read -r E; do
    S=$(kubectl get --raw "$B/query?query=$E" | grep -o '"metric"' | wc -l)
    D=$(python3 -c 'import sys,urllib.parse as u; print(u.unquote(sys.argv[1]))' "$E")
    printf '%3s | %s\n' "$S" "$(echo "$D" | cut -c1-90)"
  done

  echo "### 3. o sidecar do Grafana pegou?   $(date +%T)"
  sleep 60
  kubectl logs -n monitoring deploy/monitoring-grafana --all-containers --since=3m 2>&1 \
    | grep -i 'd05' | tail -6 | cut -c1-200
} 2>&1 | tee d05-g-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 17:24, [log](../logs-analysis/d05-g-sabdiia01-2026-11-10-1724.log)):** os dois `ConfigMap` aplicados; as 30 consultas devolvem 1 a 4 séries; o *sidecar* gravou os dois painéis em `/tmp/dashboards/` 1 s depois.

Depois, abra `http://192.168.50.162` → *Dashboards* → **vLLM e GPU** e **vLLM Route** (até 2026-11-11, "D-05 — vLLM
e GPU" e "D-05 — Kong (rota do vLLM)"). O que se vê na tela não é evidência; o log do G é.

**Renomear um painel:** troque o `"title"` no JSON e rode de novo o envio e o Bloco G. O `uid` (`d05-vllm-gpu`,
`d05-kong`) não muda, então o Grafana substitui o painel em vez de criar um segundo. O nome do arquivo, do `ConfigMap`
e do `uid` continuam com `d05`, porque o G e o G-desfazer os encontram por esse nome e pelo rótulo `decisao=d-05`.

**Resultado da troca de nomes (2026-11-11 10:04, [log](../logs-analysis/d05-g-sabdiia01-2026-11-11-1004.log)):** os
`sha256` batem com os JSON renomeados do repositório. Os dois `ConfigMap` foram atualizados no lugar (idade de 16 h, sem
recriar) e o *sidecar* regravou os dois arquivos no mesmo segundo. As 30 consultas devolveram 1 a 4 séries, agora com
tráfego no Kong (2 códigos HTTP, 1 série de erro 4xx/5xx).

**Etiquetas (2026-11-11):** sem `d-05` nos dois painéis; "vLLM e GPU" fica com `vllm` e `gpu`, "vLLM Route" com `vllm` e
`kong`. Pelo filtro `vllm`, a lista de *Dashboards* do Grafana mostra os dois. Aplicado pelo G às 10:12
([log](../logs-analysis/d05-g-sabdiia01-2026-11-11-1012.log)): `sha256` iguais aos JSON do repositório, *sidecar*
regravou os dois em 13:12:16 UTC, 30 consultas com ao menos 1 série.

**Réplicas pelo nome do nó (2026-11-11):** o `/metrics` do vLLM só traz o rótulo `pod` (o nome muda a cada
*rollout*, ex. `vllm-server-58699c67bf-4sn8m`); o painel "vLLM e GPU" agora cruza cada série com
`kube_pod_info` (do *kube-state-metrics* do *chart*, que liga *pod* a `node`) e agrega por `node`:

```promql
sum by (node) (vllm:num_requests_running{namespace="vllms"}
  * on (namespace, pod) group_left (node) max by (namespace, pod, node) (kube_pod_info{namespace="vllms"}))
```

O mesmo vale para as 9 agregações por réplica, com a legenda `{{node}}`. O cruzamento funciona também para o histórico,
porque o `kube_pod_info` já é coletado. Durante um *rollout*, o *pod* velho e o novo do mesmo nó somam numa linha só.
**Expectativa do G:** as 9 consultas trocadas devolvem 3 séries (uma por nó); 0 séries indicaria `kube_pod_info` sem os
rótulos `namespace`/`pod` do *pod* `[hipótese: não conferido no log]`.

**Resultado (2026-11-11 10:38, [log](../logs-analysis/d05-g-sabdiia01-2026-11-11-1038.log)):** `sha256` do painel novo
igual ao do repositório; as 9 consultas cruzadas com `kube_pod_info` devolvem **3 séries** cada; as outras 21, o mesmo de
antes. O *sidecar* regravou só o painel do vLLM, porque o do Kong não mudou. O log conta as séries, mas não mostra os
valores de `node` (`sabdiia01..03` só na tela `[não verificado no log]`).

### G-desfazer — Tira os painéis (servidor `sabdiia01`, bash)

```bash
kubectl delete configmap -n vllms -l grafana_dashboard=1,decisao=d-05
```

## Alertas (Bloco A, A-desfazer)

Um `PrometheusRule` ([configs/d05-alertas.yaml](../configs/d05-alertas.yaml)) com 11 alertas em 3 grupos. Limiares
tirados do estudo: fila, *KV cache*, preempções e latência do AC-31 (Nemo, 32 usuários por GPU: fila 0, *KV cache* máx.
34 %, 0 preempções, p95 de 25 s por pergunta); *clock* e temperatura do AC-17 (estrangulamento: SM de 1560 para ~400 MHz,
a partir de 82 °C). Os do Kong (5xx acima de 5 %, 429 por 10 min) são escolha de operação.

Nomes sem o prefixo `D05` e rótulo `servico: vllm` desde 2026-11-11 (Bloco N); os blocos M2 a M4 abaixo são histórico e
procuram `D05TesteEmail`: para testar o e-mail hoje, use o N.

| Grupo | Alerta | Dispara quando | Gravidade |
|---|---|---|---|
| vLLM | `VllmReplicaFora` | menos de 3 réplicas com `/metrics` de pé, por 3 min | critical |
| | `VllmFila` | fila > 0 numa réplica por 5 min | warning |
| | `VllmKvCacheAlto` | *KV cache* > 80 % por 5 min | warning |
| | `VllmPreempcoes` | alguma preempção em 10 min | warning |
| | `VllmLatenciaAlta` | p95 por chamada > 25 s **e** ao menos 20 chamadas em 10 min (piso desde 2026-11-30, A3), por 10 min | warning |
| | `VllmFilaLonga` | p95 da espera na fila > 10 s numa réplica, por 10 min (desde 2026-11-30, A3) | warning |
| GPU | `GpuEstrangulada` | SM < 1000 MHz com uso > 50 %, por 2 min | critical |
| | `GpuQuente` | > 80 °C por 5 min | warning |
| | `GpuSemMetricas` | DCGM em menos de 3 nós, por 5 min | warning |
| Kong | `KongErros5xx` | > 5 % de 5xx (com tráfego), por 5 min | critical |
| | `KongLimiteDoAtor` | um ator com 429 por 10 min | warning |
| | `KongSemMetricas` | Prometheus sem a porta 8100 do Kong, por 5 min | warning |

Os alertas aparecem no Prometheus, no Alertmanager e no Grafana (*Alerting* → *Alert rules*, fonte Prometheus). **Ninguém
é avisado por e-mail ou mensagem** enquanto o Alertmanager não tiver um *receiver* de verdade: o bloco mostra os que
existem. Para mudar um limiar: edite o YAML e rode o A de novo.

Envie o arquivo (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
scp C:\www\vllm-master\configs\d05-alertas.yaml "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

### Bloco A — Aplica os alertas (servidor `sabdiia01`, bash)

**Expectativa (escrita antes):** `ruleSelector` do Prometheus = `release: monitoring`; o *webhook* do operador aceita as
11 expressões no `--dry-run=server`; os 3 grupos `d05-*` carregados em até 5 min, as 11 regras com `health` `ok` e estado
`inactive` (sem carga, nada dispara); o Alertmanager só com os *receivers* padrão do *chart* (`null`) `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 A: alertas (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  command -v python3 >/dev/null || { echo "ABORTA: sem python3"; exit 1; }
  NS=vllms; M=d05-alertas.yaml
  NOVO='kube_pod_info'   # texto que só a versão nova das regras tem; o passo 2 espera o Prometheus carregá-la
  [ -f $M ] || { echo "ABORTA: $M ausente; envie o arquivo"; exit 1; }
  grep -q "$NOVO" $M || { echo "ABORTA: $M antigo"; exit 1; }
  sha256sum $M
  echo "### 0. que PrometheusRule o Prometheus carrega?   $(date +%T)"
  RS=$(kubectl get prometheus -n monitoring -o jsonpath='{.items[0].spec.ruleSelector}')
  echo "ruleSelector: $RS"
  echo "ruleNamespaceSelector: $(kubectl get prometheus -n monitoring \
    -o jsonpath='{.items[0].spec.ruleNamespaceSelector}')"
  [ "$RS" = '{"matchLabels":{"release":"monitoring"}}' ] \
    || { echo "ABORTA: seletor diferente do esperado; ajuste o rótulo do YAML"; exit 1; }

  echo "### 1. validação (webhook do operador) e aplicação   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou as regras"; exit 1; }
  kubectl apply -f $M
  kubectl get prometheusrule -n $NS

  echo "### 2. regras carregadas? (até 5 min)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for i in $(seq 1 20); do
    R=$(kubectl get --raw "$B/rules")
    echo "$R" | grep -q '"name":"d05-kong"' && echo "$R" | grep -q "$NOVO" && break; sleep 15; done
  echo "esperou $((i*15)) s"
  kubectl get --raw "$B/rules" > d05-regras.json
  python3 -c 'import json
for g in json.load(open("d05-regras.json"))["data"]["groups"]:
    if not g["name"].startswith("d05"): continue
    for r in g["rules"]:
        print(g["name"], r["name"], r.get("health"), r.get("state"), r.get("lastError", ""))'

  echo "### 3. Alertmanager: rotas e receivers (só nomes)   $(date +%T)"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    if l.strip().startswith(("receiver:", "- name:", "- receiver:")): print(l)'
  echo "### 4. alertas do vLLM disparando agora (rótulo servico=vllm; até 2026-11-11, nomes D05*)"
  kubectl get --raw "$B/alerts" | python3 -c 'import json,sys
for a in json.load(sys.stdin)["data"]["alerts"]:
    if a["labels"].get("servico") == "vllm": print(a["labels"]["alertname"], a["state"])'
  rm -f d05-regras.json
} 2>&1 | tee d05-a-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 17:49, [log](../logs-analysis/d05-a-sabdiia01-2026-11-10-1749.log)):** `ruleSelector` `release: monitoring`; as 11 regras aceitas
pelo *webhook* e carregadas em 60 s, nenhuma com erro; o grupo `d05-vllm` já avaliado (5 `ok`, `inactive`), `d05-gpu` e
`d05-kong` ainda `unknown` (lidos antes da 1ª avaliação `[hipótese]`); nenhum alerta disparando. **Alertmanager só com o
*receiver* `"null"`: os alertas não chegam a ninguém.**

**Alertas pelo nome do nó (2026-11-11):** `D05VllmFila`, `D05VllmKvCacheAlto` e `D05VllmPreempcoes` passam a agregar
por `node, pod` com o mesmo cruzamento com `kube_pod_info` dos painéis; o assunto do e-mail diz o nó (ex. "Réplica de
sabdiia02 …") e a descrição mantém o *pod* para o `kubectl`. O passo 2 do A agora espera o texto `kube_pod_info` nas
regras carregadas: só o nome do grupo não distinguia a versão nova da velha. **Expectativa do A rodado de novo:** *webhook*
aceita; `prometheusrule ... configured`; as 11 regras `ok` e `inactive` em até ~2 min; o Alertmanager com `d05-email`.

**Resultado (2026-11-11 10:48, [log](../logs-analysis/d05-a-sabdiia01-2026-11-11-1048.log)):** `sha256` igual ao do
repositório; *webhook* aceitou e `d05-alertas configured`. As regras novas (com `kube_pod_info`) já estavam carregadas na
1ª leitura, 2 s depois do `apply`: o "esperou 15 s" do log conta a volta do laço, não espera real. As 11 regras estão `ok`
e `inactive`. O Alertmanager está com a rota e o *receiver* `d05-email`, e nenhum alerta `D05` está disparando.

### A-confere — As regras avaliadas (11 até 2026-11-30, 12 desde o A3) (servidor `sabdiia01`, bash; só leitura)

**Expectativa:** as 11 com `health` `ok`; estado `inactive`, salvo carga ou GPU quente no momento.

**Resultado (2026-11-10 17:54, [log](../logs-analysis/d05-a-confere-sabdiia01-2026-11-10-1754.log)):** as 11 `ok`, `inactive`. O `unknown` do A era só a 1ª avaliação pendente.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 A-confere (só leitura)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  kubectl get --raw "$B/rules" | python3 -c 'import json,sys
for g in json.load(sys.stdin)["data"]["groups"]:
    if g["name"].startswith("d05"):
        print(g["name"], "avaliado em", g.get("lastEvaluation", "?"))
        for r in g["rules"]:
            print("  ", r["name"], r.get("health"), r.get("state"), r.get("lastError", ""))'
} 2>&1 | tee d05-a-confere-$(hostname -s)-$(date +%F-%H%M).log
```

### A3 — Latência com piso de volume e espera na fila (servidor `sabdiia01`, bash; 2026-11-30)

**Por quê (AC-48).** Em 2026-11-30, `VllmLatenciaAlta` disparou duas vezes com 1 a 5 chamadas em 10 min e nunca mais
de 1 simultânea por réplica. O p95 era o da chamada mais longa: leitura de *prompts* de até 13.513 *tokens*
([L1](../logs-analysis/l1-alertas-latencia-sabdiia01-2026-11-30-1144.log)). Escolha do usuário (opção 3):
- `VllmLatenciaAlta` só dispara com ao menos 20 chamadas em 10 min;
- nova regra `VllmFilaLonga`: p95 da espera na fila (`vllm:request_queue_time_seconds`) > 10 s numa réplica.

Os dois limiares são escolha de operação, sem medida. A métrica de fila e o cruzamento com `kube_pod_info` são os
mesmos dos painéis (Bloco G). Passam a ser 12 regras.

**Cópia e desfazer:** a seção 0 grava `d05-alertas-antes-<data>.yaml` (o objeto do *cluster*). Para desfazer, envie a
versão anterior do repositório e aplique-a. No notebook, use o **Git Bash**, não o PowerShell: no 5.1, o `>` grava em
UTF-16. Rode `git -C /c/www/vllm-master show HEAD:configs/d05-alertas.yaml > /tmp/d05-alertas.yaml` e envie esse arquivo
por `scp` para `/home/utec/vllm-estudo/`. Depois, no servidor, `kubectl apply -f d05-alertas.yaml`.

**Antes:** envie o arquivo novo com o `scp` do Bloco A (topo desta seção).

**Expectativa (escrita antes):**
- `--dry-run=server` aceita;
- `d05-alertas configured`;
- em até ~2 min, o grupo `d05-vllm` com 6 regras, `VllmFilaLonga` entre elas, todas `ok`;
- `VllmLatenciaAlta` e `VllmFilaLonga` `inactive`, porque o tráfego de agora é baixo;
- 12 regras `d05` no total.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 A3: piso na latência e VllmFilaLonga (AC-48)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  command -v python3 >/dev/null || { echo "ABORTA: sem python3"; exit 1; }
  NS=vllms; M=d05-alertas.yaml; NOVO=VllmFilaLonga
  [ -f $M ] || { echo "ABORTA: $M ausente; envie o arquivo"; exit 1; }
  grep -q "$NOVO" $M || { echo "ABORTA: $M antigo (sem $NOVO); envie o arquivo novo"; exit 1; }
  sha256sum $M
  echo "### 0. cópia do que está no cluster   $(date +%T)"
  kubectl get prometheusrule d05-alertas -n $NS -o yaml > d05-alertas-antes-$(date +%F-%H%M).yaml
  ls -l d05-alertas-antes-*.yaml | tail -1
  echo "### 1. validação e aplicação   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou as regras"; exit 1; }
  kubectl apply -f $M
  echo "### 2. regras carregadas? (até 5 min)   $(date +%T)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  for i in $(seq 1 20); do
    kubectl get --raw "$B/rules" | grep -q "\"name\":\"$NOVO\"" && break; sleep 15; done
  echo "laço: $i volta(s)"
  kubectl get --raw "$B/rules" > d05-regras.json
  python3 -c 'import json
n = 0
for g in json.load(open("d05-regras.json"))["data"]["groups"]:
    if not g["name"].startswith("d05"): continue
    for r in g["rules"]:
        n += 1
        print(g["name"], r["name"], r.get("health"), r.get("state"), r.get("lastError", ""))
print(n, "regras d05")'
  rm -f d05-regras.json
} 2>&1 | tee d05-a3-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-30 12:22, [log](../logs-analysis/d05-a3-sabdiia01-2026-11-30-1222.log)):** `sha256` igual ao do
repositório, cópia gravada, *webhook* aceitou, `configured`. Em ~15 s havia 12 regras `d05`. As de `d05-gpu` e `d05-kong`
estavam `ok`/`inactive`, e as 6 de `d05-vllm` `unknown`: o grupo recarregado ainda não tinha sido avaliado, como no
A de 2026-11-10. **A-confere de 12:27 ([log](../logs-analysis/d05-a-confere-sabdiia01-2026-11-30-1227.log)):** as 12 `ok`
e `inactive`, sem `lastError`.

### Onde os alertas aparecem no Grafana

As 11 regras são do Prometheus (`PrometheusRule`), não do Grafana. O Grafana só as mostra lendo a fonte de dados, como
regras **"gerenciadas pela fonte de dados"** (*Data source-managed*), separadas das *Grafana-managed*. O *chart* 91.3.0
cria a fonte `Prometheus` (`uid: prometheus`) sem o campo `manageAlerts`, ou seja, com o padrão do Grafana. Cria também a
fonte `Alertmanager` (`uid: alertmanager`, `implementation: prometheus`) [F-053, conferido em 2026-11-11]. Caminhos na
tela:
- **Alerting → Alert rules**, seção *Data source-managed* → `Prometheus` → grupos `d05-vllm`, `d05-gpu`, `d05-kong`
  (o Grafana do *cluster* é o 13.2.1: pode ser preciso filtrar, veja o resultado do G-alertas) `[hipótese: rótulos da tela]`;
- **Alerting → Active notifications** (ou *Alert groups*), com `Alertmanager` escolhido no seletor de Alertmanager do
  topo: os alertas **disparando**, agrupados por `alertname`.

Se nada disso aparecer, rode o G-alertas.

### G-alertas — O Grafana enxerga as regras do Prometheus? (servidor `sabdiia01`, bash; só leitura)

Lê a senha do `admin` do Secret do Grafana, sem imprimi-la, e pergunta à API do Grafana: versão; fontes de dados com
`manageAlerts`; regras que o Grafana lê do Prometheus.

**Expectativa (escrita antes) `[hipótese]`:** Grafana 12.x; `Prometheus` com `manageAlerts` ausente (= padrão);
`Alertmanager` presente; pela API do Grafana, os 3 grupos `d05-*` com 11 regras. Se a API listar as regras e a tela não,
o problema é de tela ou filtro. Se a API não listar, é a fonte de dados ou um padrão do Grafana desligado
(`[unified_alerting] default_manage_alerts_ui_toggle`).

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 G-alertas (só leitura)"
  G=http://192.168.50.162
  GP=$(kubectl get secret monitoring-grafana -n monitoring -o jsonpath='{.data.admin-password}' | base64 -d)
  [ -n "$GP" ] || { echo "ABORTA: sem a senha do admin no Secret"; exit 1; }
  echo "### 1. versão";  curl -s -m 10 $G/api/health; echo
  echo "### 2. fontes de dados"
  curl -s -m 10 -u "admin:$GP" $G/api/datasources | python3 -c 'import json,sys
for d in json.load(sys.stdin):
    print(d["name"], d["type"], d["uid"], "manageAlerts=", d.get("jsonData", {}).get("manageAlerts", "(padrão)"))'
  echo "### 3. regras do Prometheus vistas pelo Grafana"
  curl -s -m 20 -u "admin:$GP" "$G/api/prometheus/prometheus/api/v1/rules" | python3 -c 'import json,sys
r = json.load(sys.stdin)
gs = r.get("data", {}).get("groups", [])
print("status", r.get("status"), "| grupos", len(gs), "| erro", r.get("error", ""))
for g in gs:
    if g["name"].startswith("d05"): print(g["name"], [x["name"] for x in g["rules"]])'
  unset GP
} 2>&1 | tee d05-g-alertas-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-11 11:33, [log](../logs-analysis/d05-g-alertas-sabdiia01-2026-11-11-1133.log)):** **Grafana
13.2.1** (não 12); as fontes `Prometheus` e `Alertmanager` estão com `manageAlerts` no padrão; pela API do Grafana,
`status success`, **38 grupos**, entre eles os 3 `d05-*` com as 11 regras. O Grafana lê as regras; se a tela não as
mostra, é tela ou filtro: na lista de *Alert rules* elas se misturam aos 35 grupos padrão do *chart*. No filtro, use a
busca `group:d05` ou a opção *rule source* = fonte de dados `[hipótese: sintaxe da busca na 13.2; a doc lista os filtros
"evaluation group", "data source" e "rule source"]`. A partir da 13.3, a lista principal deixa de mostrar regras de fonte de
dados, que passam a um *plugin* próprio (*Prometheus Alerting*); isso entra num *upgrade* do Grafana.

### A-desfazer — Tira os alertas (servidor `sabdiia01`, bash)

```bash
kubectl delete prometheusrule d05-alertas -n vllms
```

## Avisos por e-mail (Bloco M, M-desfazer)

**Autorizado pelo administrador em 2026-11-10.** Os alertas com `decisao: d-05` (os 11 do Bloco A) passam a ir por e-mail
para `wsantos-min@abdi.com.br`, de `noreply@abdi.com.br`, por `correio.abdi.com.br:587` (STARTTLS), agrupados por
alerta, repetidos a cada 4 h enquanto durarem e com aviso de resolvido. O resto continua no *receiver* `'null'`.
*Values*: [d05-alertmanager-email-values.yaml](../configs/d05-alertmanager-email-values.yaml) [F-053, F-055].

**A senha não entra no repositório nem no log.** Ela está em `credenciais-email.txt` no notebook (fora do Git pelo
`.gitignore`). O bloco lê o arquivo no servidor, grava a senha no secret `d05-alertmanager-smtp` de `monitoring` sem
mostrá-la e apaga a cópia do servidor (`shred`). O Alertmanager lê a senha do arquivo montado
(`smtp_auth_password_file`).

Envie os dois arquivos (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
scp C:\www\vllm-master\credenciais-email.txt C:\www\vllm-master\configs\d05-alertmanager-email-values.yaml `
  "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

### Bloco M — E-mail no Alertmanager e alerta de teste (servidor `sabdiia01`, bash)

Antes do `upgrade`, compara o manifesto da última revisão `deployed` com o *cluster* (regra do AC-41) e aborta se houver
edição fora do Helm. O *pod* do Alertmanager é recriado (o secret novo entra como volume): silêncios criados à mão se
perdem (ele está em `emptyDir`). O teste do e-mail é o M2, logo abaixo.

**Expectativa (escrita antes):** nenhuma diferença no `kubectl diff`; secret criado com 1 chave; revisão 4 `deployed`;
Alertmanager `2/2` de novo; *receivers* `null` e `d05-email`; o teste aparece no Alertmanager e, em até 1 min, chega
um e-mail "[FIRING:1] D05TesteEmail" e, depois de 10 min, um "[RESOLVED]". Se o servidor de e-mail usar certificado
de CA interna, o log do Alertmanager acusa erro de TLS `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M: alertas por e-mail (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; C=credenciais-email.txt
  TS=$(date +%F-%H%M)
  for F in $V $C; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  chmod 600 $C; sed -i 's/\r$//' $C   # arquivo do Windows: CRLF viraria "587\r" (§9, 2026-11-10)
  sha256sum $V
  CH=$(helm list -n $NS -o json | grep -o '"chart":"kube-prometheus-stack-[0-9.]*"' | cut -d'"' -f4)
  [ "$CH" = kube-prometheus-stack-91.3.0 ] || { echo "ABORTA: chart $CH"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100

  echo "### 1. edições fora do Helm desde a última revisão? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença"

  echo "### 2. secret com a senha (sem mostrá-la)   $(date +%T)"
  ( set +x; . ./$C
    [ -n "$MAIL_PASSWORD" ] || { echo "ABORTA: MAIL_PASSWORD vazio em $C"; exit 1; }
    grep -q "smtp_smarthost: $MAIL_HOST:$MAIL_PORT" $V \
      || { echo "ABORTA: host/porta de $C diferentes dos values"; exit 1; }
    grep -q "smtp_auth_username: $MAIL_USER" $V \
      || { echo "ABORTA: usuário de $C diferente dos values"; exit 1; }
    kubectl create secret generic d05-alertmanager-smtp -n $NS \
      --from-file=password=<(printf '%s' "$MAIL_PASSWORD") --dry-run=client -o yaml \
      | kubectl label --local -f - decisao=d-05 -o yaml | kubectl apply -f - ) || exit 1
  shred -u $C && echo "$C apagado do servidor"
  echo "chaves do secret: $(kubectl get secret d05-alertmanager-smtp -n $NS \
    -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}')"

  echo "### 3. helm upgrade   $(date +%T)"
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  kubectl rollout status statefulset/alertmanager-monitoring-kube-prometheus-alertmanager -n $NS \
    --timeout=5m
  kubectl get pods -n $NS -o wide | grep alertmanager

  echo "### 4. configuração carregada (só nomes)   $(date +%T)"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  sleep 20
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    s = l.strip()
    if s.startswith(("receiver:", "- name:", "- receiver:", "smtp_smarthost", "smtp_from", "to:",
                     "smtp_auth_password_file", "smtp_require_tls")): print(l)'

} 2>&1 | tee d05-m-$(hostname -s)-$(date +%F-%H%M).log
```

**Resultado (2026-11-10 18:14, [log](../logs-analysis/d05-m-sabdiia01-2026-11-10-1814.log)):** secret criado (chave `password`), arquivo apagado do
servidor, revisão 4 `deployed`. Mas o `rollout status` voltou antes de o operador trocar o *pod* (o mostrado ainda tinha
15 dias): a etapa 4 leu a configuração antiga (só `"null"`), e na 5 o Alertmanager estava reiniciando (`PodInitializing`,
`no endpoints`). O `POST` do teste pelo *proxy* da API do Kubernetes deu `UnsupportedMediaType`. A etapa 5 saiu do bloco;
o teste é o M2.

### M2 — Confere a configuração e testa o e-mail com uma regra que dispara (servidor `sabdiia01`, bash)

Aplica [d05-alerta-teste.yaml](../configs/d05-alerta-teste.yaml) (regra `D05TesteEmail`, `expr: vector(1)`), que passa
pelo caminho inteiro: Prometheus → Alertmanager → rota `decisao="d-05"` → e-mail. Espera o alerta chegar ao Alertmanager,
dá 90 s para o e-mail sair, mostra o log do Alertmanager e apaga a regra. Envie antes o YAML (notebook, PowerShell):
`scp C:\www\vllm-master\configs\d05-alerta-teste.yaml "<usuário>@192.168.50.151:/home/utec/vllm-estudo/"`.

**Expectativa (escrita antes):** Alertmanager `2/2` com *pod* novo; configuração com `smtp_smarthost:
correio.abdi.com.br:587`, *receiver* `d05-email` e `to: wsantos-min@abdi.com.br`; o alerta `D05TesteEmail` `active` no
Alertmanager em até 2 min; log sem erro de envio; e-mail "[FIRING:1] D05TesteEmail" na caixa; uns 5-10 min depois de
apagada a regra, "[RESOLVED]". Erro de TLS se o certificado do servidor de e-mail for de CA interna `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M2: configuração e teste do e-mail (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; T=d05-alerta-teste.yaml; P=alertmanager-monitoring-kube-prometheus-alertmanager-0
  [ -f $T ] || { echo "ABORTA: $T ausente; envie o arquivo"; exit 1; }
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  echo "### 1. pod e configuração (só nomes)   $(date +%T)"
  kubectl wait --for=condition=Ready pod/$P -n $NS --timeout=3m
  kubectl get pod $P -n $NS -o wide
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    s = l.strip()
    if s.startswith(("receiver:", "- name:", "- receiver:", "smtp_smarthost", "smtp_from", "to:",
                     "smtp_auth_password_file", "smtp_require_tls")): print(l)'

  echo "### 2. regra de teste   $(date +%T)"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22D05TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "esperou $((i*15)) s"
  kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22D05TesteEmail%22" \
    | grep -oE '"(alertname|state|decisao)":"[^"]*"' | sort | uniq -c
  sleep 90
  echo "### 3. log do Alertmanager (envio)   $(date +%T)"
  kubectl logs -n $NS $P -c alertmanager --since=5m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls' | tail -10 | cut -c1-300
  echo "### 4. apaga a regra de teste (o aviso de resolvido vem em 5-10 min)   $(date +%T)"
  kubectl delete -f $T
} 2>&1 | tee d05-m2-$(hostname -s)-$(date +%F-%H%M).log
```

Sem erro no passo 3 e sem e-mail na caixa nem no *spam*: o servidor de e-mail aceitou e não entregou (filtro,
remetente). Com erro: traga o log.

**Resultado (2026-11-10 18:23, [log](../logs-analysis/d05-m2-sabdiia01-2026-11-10-1823.log)):** configuração nova carregada (*pod* novo em `sabdiia02`); `D05TesteEmail` `active` em 60 s; 1ª tentativa recusada com `421 "4.4.2 Message submiss...` (recusa temporária do servidor de e-mail; o texto foi cortado em 300 caracteres) e `Notify success` na 7ª, 11 s depois. TLS e senha aceitos. O Alertmanager tenta de novo sozinho, então o `421` só atrasa.

**O e-mail do M2 não chegou à caixa** (usuário, 2026-11-10 ~18:40): o servidor aceitou a mensagem (`Notify success`) e
não entregou, ou entregou fora da caixa. O destino passa a ter também `wellington.santos-min@abdi.com.br`.

### M3 — Atualiza os destinatários e repete o teste (servidor `sabdiia01`, bash)

Só o `helm upgrade` com os *values* novos (o secret da senha continua; o arquivo de credenciais não é mais preciso) e o
teste do M2, com o log do Alertmanager sem cortes. Envie antes (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-alertmanager-email-values.yaml" "$c\d05-alerta-teste.yaml" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

**Expectativa (escrita antes):** sem edição fora do Helm; revisão 5 `deployed`; o Alertmanager recarrega a configuração
sem reiniciar (só o secret da configuração muda) e mostra os dois endereços em `to:`; `Notify success` (com ou sem
`421` antes); o texto inteiro do `421`, se vier.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M3: destinatários e novo teste do e-mail (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; T=d05-alerta-teste.yaml
  P=alertmanager-monitoring-kube-prometheus-alertmanager-0; TS=$(date +%F-%H%M)
  for F in $V $T; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  grep -q 'wellington.santos-min@abdi.com.br' $V || { echo "ABORTA: $V antigo"; exit 1; }
  sha256sum $V
  kubectl get secret d05-alertmanager-smtp -n $NS >/dev/null \
    || { echo "ABORTA: sem o secret"; exit 1; }
  echo "### 1. edições fora do Helm? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença"
  echo "### 2. helm upgrade   $(date +%T)"
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  echo "### 3. configuração nova carregada? (até 3 min)   $(date +%T)"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  for i in $(seq 1 12); do
    kubectl get --raw "$A/api/v2/status" 2>/dev/null | grep -q 'wellington' && break; sleep 15; done
  echo "esperou $((i*15)) s"
  kubectl get pod $P -n $NS -o wide
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    if l.strip().startswith(("- receiver:", "- name:", "to:")): print(l)'
  echo "### 4. teste   $(date +%T)"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22D05TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "esperou $((i*15)) s"; sleep 90
  kubectl logs -n $NS $P -c alertmanager --since=4m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls' | tail -10
  kubectl delete -f $T
} 2>&1 | tee d05-m3-$(hostname -s)-$(date +%F-%H%M).log
```

Se de novo `Notify success` e nada na caixa (nem no *spam*, nem na quarentena do Exchange/Office 365): o problema é
entrega dentro do servidor de e-mail. Leve a quem administra o correio o horário do envio (UTC no log), o remetente
`noreply@abdi.com.br` e os destinatários.

**Resultado (2026-11-10 18:37, [log](../logs-analysis/d05-m3-sabdiia01-2026-11-10-1837.log)):** revisão 5 `deployed`, sem edição fora do Helm; a configuração
com os dois endereços carregou em 60 s, sem reiniciar o *pod*; `D05TesteEmail` `active` em 105 s; **log do Alertmanager
vazio** (nem erro, nem `Notify success`). No M2, o `Notify success` só apareceu depois de falhas; envio que dá certo de
primeira não deixa linha nesse nível de log `[hipótese]`. O M-confere tira a dúvida pelos contadores.

### M-confere — Quantos e-mails o Alertmanager mandou e quantos falharam (servidor `sabdiia01`, bash; só leitura)

Lê do Prometheus os contadores do próprio Alertmanager (o *job* dele já é coletado: AC-38) para a integração `email`.

**Expectativa:** notificações de e-mail ≥ 4 (FIRING e RESOLVED do M2 e do M3), falhas = 0; tentativas falhas ≥ 6 (o
`421` do M2) `[hipótese: nomes das métricas]`.

**Resultado (2026-11-10 18:45, [log](../logs-analysis/d05-m-confere-sabdiia01-2026-11-10-1845.log)):** `alertmanager_notifications_total` 3 (FIRING e RESOLVED do M2, FIRING do M3; o RESOLVED do M3 ainda não tinha saído), `notifications_failed_total` 0 em todos os motivos, `notification_requests_total` 9 e `requests_failed_total` 6 (as 6 recusas `421` do M2). O servidor de e-mail aceitou as 3 mensagens.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M-confere: contadores de e-mail (só leitura)"
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  Q='%7B__name__%3D~%22alertmanager_notification.%2A%22%2Cintegration%3D%22email%22%7D'
  kubectl get --raw "$B/query?query=$Q" | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    m = r["metric"]
    print(m["__name__"], m.get("reason", ""), m.get("pod", ""), r["value"][1])'
} 2>&1 | tee d05-m-confere-$(hostname -s)-$(date +%F-%H%M).log
```

**Os e-mails do M2 e do M3 não chegaram a nenhuma das duas caixas** (usuário, 2026-11-11). O usuário leva o caso a quem
administra o correio e pede um teste com um endereço pessoal fora do domínio, `santos-wellington@hotmail.com`.

### M4 — Acrescenta um destinatário fora do domínio e repete o teste (servidor `sabdiia01`, bash)

O M4 separa duas situações. Se só o Hotmail recebe, o correio aceita e não entrega dentro do próprio domínio. Se nenhum
recebe, o problema está na saída do `noreply@abdi.com.br` como um todo. O bloco é o M3 com o novo endereço e com os
contadores do M-confere antes e depois. Envie antes (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-alertmanager-email-values.yaml" "$c\d05-alerta-teste.yaml" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

**Expectativa (escrita antes):** sem edição fora do Helm; revisão 6 `deployed`; os três endereços em `to:` em até
3 min, sem reiniciar o *pod*; `alertmanager_notifications_total` de e-mail sobe 1 (uma mensagem com os três
destinatários) e as falhas ficam em 0. Um `5xx` de *relay* recusado (por exemplo `550 5.7.x`) faria a falha subir e
apareceria no log `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M4: destinatário fora do domínio (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; T=d05-alerta-teste.yaml
  P=alertmanager-monitoring-kube-prometheus-alertmanager-0; TS=$(date +%F-%H%M)
  for F in $V $T; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  grep -q 'santos-wellington@hotmail.com' $V || { echo "ABORTA: $V antigo"; exit 1; }
  sha256sum $V
  kubectl get secret d05-alertmanager-smtp -n $NS >/dev/null || { echo "ABORTA: sem o secret"; exit 1; }
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  Q='%7B__name__%3D~%22alertmanager_notification.%2A%22%2Cintegration%3D%22email%22%7D'
  conta() { kubectl get --raw "$B/query?query=$Q" | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    m = r["metric"]
    if float(r["value"][1]) or not m.get("reason"):
        print(m["__name__"], m.get("reason", ""), r["value"][1])'; }
  echo "### 0. contadores antes   $(date +%T)"; conta
  echo "### 1. edições fora do Helm? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença"
  echo "### 2. helm upgrade   $(date +%T)"
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  echo "### 3. configuração nova carregada? (até 3 min)   $(date +%T)"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  for i in $(seq 1 12); do
    kubectl get --raw "$A/api/v2/status" 2>/dev/null | grep -q 'hotmail' && break; sleep 15; done
  echo "esperou $((i*15)) s"
  kubectl get pod $P -n $NS -o wide
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    if l.strip().startswith(("- receiver:", "- name:", "to:")): print(l)'
  echo "### 4. teste   $(date +%T) = $(date -u +%T) UTC"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22D05TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "esperou $((i*15)) s; ativo às $(date -u +%T) UTC"; sleep 120
  kubectl logs -n $NS $P -c alertmanager --since=5m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls' | tail -10
  kubectl delete -f $T
  echo "### 5. contadores depois (a coleta é a cada 30 s)   $(date +%T)"; sleep 45; conta
} 2>&1 | tee d05-m4-$(hostname -s)-$(date +%F-%H%M).log
```

Confira as três caixas (e o *lixo eletrônico* do Hotmail) por volta do horário UTC do passo 4 menos 3 h.

**Resultado (2026-11-11 09:43, [log](../logs-analysis/d05-m4-sabdiia01-2026-11-11-0943.log)):** revisão 6 `deployed`,
sem edição fora do Helm; os três endereços carregados em 45 s, sem reiniciar o *pod*; teste ativo às 12:45:27 UTC;
`alertmanager_notifications_total` de e-mail 4 → 5 e tentativas recusadas paradas em 6; log do Alertmanager vazio.
**Chegou só no Hotmail** (usuário). Uma única transação SMTP levou os três destinatários. Por isso o servidor de e-mail
entrega para fora, mas não para dentro do próprio domínio `[hipótese: filtro anti-spoofing, quarentena ou regra de
transporte]`. Para quem administra o correio: remetente `noreply@abdi.com.br`, 12:45-12:46 UTC de 2026-11-11, mesma
mensagem entregue ao Hotmail e não às caixas `@abdi.com.br`.

### N — Tira o "D05" dos e-mails (servidor `sabdiia01`, bash)

Pedido do usuário (2026-11-11): os e-mails não citam a decisão. Hoje "D05" aparece no nome do alerta (`D05VllmFila`) e
"d-05" no assunto, porque o assunto padrão do Alertmanager lista os valores dos rótulos comuns, e um deles é `decisao`.
Mudanças:
- os 11 alertas e o de teste perdem o prefixo `D05` (`VllmFila`, `GpuQuente`, `TesteEmail`...);
- o rótulo de roteamento dos alertas passa de `decisao: d-05` para `servico: vllm`;
- a rota e o *receiver* do Alertmanager passam a `servico = "vllm"` → `vllm-email`.

Junto, os textos que aparecem no Grafana e nos e-mails perdem as siglas do estudo (`AC-xx`, `PD-38`, `F-049`, `§2`,
"Bloco"), reescritos para quem opera sem o estudo à mão. Os painéis vão pelo Bloco G, rodado depois do N.

O objeto `PrometheusRule` continua com `decisao=d-05` nos metadados. A ordem importa: o Alertmanager muda primeiro.
Entre os passos 2 e 3, um alerta que disparasse ainda com o rótulo antigo cairia no `'null'`; hoje nenhum dispara.
Envie antes (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-alertmanager-email-values.yaml" "$c\d05-alertas.yaml" "$c\d05-alerta-teste.yaml" `
  "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

**Expectativa (escrita antes):** sem edição fora do Helm; revisão 7 `deployed`; a configuração com `vllm-email` carregada
sem reiniciar o *pod*; regras novas carregadas, 11 `ok` e `inactive`, nenhuma com `D05`; teste `TesteEmail` ativo;
`notifications_total` de e-mail +1, falhas 0. No Hotmail chega um e-mail com assunto `[FIRING:1] TesteEmail (vllm
warning)` `[hipótese: formato do assunto padrão]`, sem "D05" nem "d-05".

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 N: e-mails sem D05 (PD-38)"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; M=d05-alertas.yaml
  T=d05-alerta-teste.yaml; P=alertmanager-monitoring-kube-prometheus-alertmanager-0; TS=$(date +%F-%H%M)
  for F in $V $M $T; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  grep -q 'vllm-email' $V && ! grep -q 'alert: D05' $M $T || { echo "ABORTA: arquivos antigos"; exit 1; }
  sha256sum $V $M $T
  kubectl get secret d05-alertmanager-smtp -n $NS >/dev/null || { echo "ABORTA: sem o secret"; exit 1; }
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  Q='%7B__name__%3D~%22alertmanager_notification.%2A%22%2Cintegration%3D%22email%22%7D'
  conta() { kubectl get --raw "$B/query?query=$Q" | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    m = r["metric"]
    if m["__name__"].endswith("_total") and (float(r["value"][1]) or not m.get("reason")):
        print(m["__name__"], m.get("reason", ""), r["value"][1])'; }
  echo "### 0. cópias e contadores antes   $(date +%T)"
  kubectl get prometheusrule d05-alertas -n vllms -o yaml > d05-alertas-antes-$TS.yaml
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  conta
  echo "### 1. edições fora do Helm? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença"
  echo "### 2. Alertmanager: rota servico=vllm   $(date +%T)"
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  for i in $(seq 1 12); do
    kubectl get --raw "$A/api/v2/status" 2>/dev/null | grep -q 'vllm-email' && break; sleep 15; done
  echo "configuração nova após $(( (i-1)*15 )) s"
  kubectl get pod $P -n $NS -o wide
  kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
c = json.load(sys.stdin)["config"]["original"]
for l in c.splitlines():
    if l.strip().startswith(("- receiver:", "- name:", "matchers:", "- servico", "- decisao")): print(l)'
  echo "### 3. regras sem D05   $(date +%T)"
  kubectl apply --dry-run=server -f $M || { echo "ABORTA: o cluster recusou as regras"; exit 1; }
  kubectl apply -f $M
  for i in $(seq 1 20); do
    kubectl get --raw "$B/rules" | grep -q '"name":"VllmFila"' && break; sleep 15; done
  echo "regras novas após $(( (i-1)*15 )) s"
  kubectl get --raw "$B/rules" | python3 -c 'import json,sys
for g in json.load(sys.stdin)["data"]["groups"]:
    if g["name"].startswith("d05"):
        for r in g["rules"]:
            print(g["name"], r["name"], r.get("health"), r.get("state"), r.get("labels", {}))'
  echo "### 4. teste   $(date +%T) = $(date -u +%T) UTC"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "ativo às $(date -u +%T) UTC"; sleep 120
  kubectl logs -n $NS $P -c alertmanager --since=5m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls' | tail -10
  kubectl delete -f $T
  echo "### 5. contadores depois   $(date +%T)"; sleep 45; conta
} 2>&1 | tee d05-n-$(hostname -s)-$(date +%F-%H%M).log
```

Depois, confira no Hotmail o assunto e o corpo do e-mail de teste e do "resolvido", que chega uns 5 min depois.

**Resultado (2026-11-11 11:10, [log](../logs-analysis/d05-n-sabdiia01-2026-11-11-1110.log)):** `sha256` dos três
arquivos iguais aos do repositório; revisão 6 sem edição fora do Helm; revisão 7 `deployed`. A rota `servico="vllm"` e o
*receiver* `vllm-email` foram carregados em 60 s, sem reiniciar o *pod*. As 11 regras novas, sem `D05` e com `servico: vllm`,
foram carregadas em 45 s, mas estavam `unknown` na leitura (1ª avaliação pendente, como no A de 2026-11-10); o A-confere
fecha isso. `TesteEmail` ficou ativo às 14:14:06 UTC. `alertmanager_notifications_total` de e-mail foi de 6 para 7, e as
tentativas recusadas ficaram em 6. Os textos dos painéis foram aplicados pelo G às 11:21
([log](../logs-analysis/d05-g-sabdiia01-2026-11-11-1121.log)): `sha256` iguais aos do repositório, *sidecar* regravou os
dois e as 30 consultas devolveram séries. **A-confere às 11:25 ([log](../logs-analysis/d05-a-confere-sabdiia01-2026-11-11-1125.log)):
as 11 regras `ok` e `inactive`**, os 3 grupos avaliados entre 14:24:33 e 14:24:57 UTC. O usuário confirmou no Hotmail os
e-mails do teste (disparo e resolvido) sem "D05", "d-05" nem siglas do estudo.

**N-desfazer** (servidor `sabdiia01`, bash): volta o Alertmanager à revisão 6 (M4) e as regras à cópia mais recente do
passo 0.

```bash
cd /home/utec/vllm-estudo && C=$(ls -t d05-alertas-antes-*.yaml | head -1) && echo "cópia: $C"
helm rollback monitoring 6 -n monitoring --wait --timeout 10m && kubectl replace -f "$C"
```

### M5 — Troca o servidor de e-mail para `smtp.abdi.com.br:25`, sem autenticação (servidor `sabdiia01`, bash)

Pedido do usuário (2026-11-17). *Values*: [d05-alertmanager-email-values.yaml](../configs/d05-alertmanager-email-values.yaml).
O cabeçalho do arquivo registra o que foi conferido no código da `v0.34.0` [F-060]: sem usuário, o Alertmanager não autentica.
Com `smtp_require_tls: false`, ele não tenta STARTTLS e a mensagem vai sem TLS. As chaves de autenticação vão como
`null`, porque com `--reuse-values` a chave ausente manteria o valor da revisão anterior. O passo 2 confere isso.
Destinatários e rota não mudam. Envie antes (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-alertmanager-email-values.yaml" "$c\d05-alerta-teste.yaml" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

**Expectativa (escrita antes):** sem edição fora do Helm; nova revisão `deployed` (8, se nada mudou desde o N); a
configuração carregada sem reiniciar o *pod*, com `smtp_smarthost: smtp.abdi.com.br:25`, `smtp_require_tls: false` e
sem `smtp_auth_username` nem `smtp_auth_password_file`. `TesteEmail` fica ativo. O contador `notifications_total` de
e-mail sobe 1 e as falhas não sobem. Se o *pod* não alcançar `smtp.abdi.com.br:25` (DNS ou *firewall*), as falhas
sobem e o log do Alertmanager mostra o erro de conexão. Se as caixas `@abdi.com.br` passarem a receber, o servidor
novo resolve a entrega interna `[hipótese]`.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M5: smtp.abdi.com.br:25 sem autenticação"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; T=d05-alerta-teste.yaml
  P=alertmanager-monitoring-kube-prometheus-alertmanager-0; TS=$(date +%F-%H%M)
  for F in $V $T; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  grep -q 'smtp.abdi.com.br:25' $V || { echo "ABORTA: $V antigo"; exit 1; }
  sha256sum $V $T
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  Q='%7B__name__%3D~%22alertmanager_notification.%2A%22%2Cintegration%3D%22email%22%7D'
  conta() { kubectl get --raw "$B/query?query=$Q" | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    m = r["metric"]
    if m["__name__"].endswith("_total") and (float(r["value"][1]) or not m.get("reason")):
        print(m["__name__"], m.get("reason", ""), r["value"][1])'; }
  smtp() { kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
for l in json.load(sys.stdin)["config"]["original"].splitlines():
    if l.strip().startswith("smtp_"): print(l)'; }
  echo "### 0. cópia, configuração e contadores antes   $(date +%T)"
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  smtp; conta
  echo "### 1. edições fora do Helm? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença; desfazer = helm rollback $REL $ULT -n $NS"
  echo "### 2. helm upgrade   $(date +%T)"
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  for i in $(seq 1 12); do
    kubectl get --raw "$A/api/v2/status" 2>/dev/null | grep -q 'smtp.abdi.com.br:25' && break; sleep 15; done
  echo "configuração nova após $(( (i-1)*15 )) s"
  kubectl get pod $P -n $NS -o wide
  smtp
  smtp | grep -q smtp_auth_ && echo "ATENÇÃO: a autenticação continua na configuração (o null não apagou)"
  echo "### 3. teste   $(date +%T) = $(date -u +%T) UTC"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "ativo às $(date -u +%T) UTC"; sleep 120
  kubectl logs -n $NS $P -c alertmanager --since=5m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls|dial' | tail -10 | cut -c1-400
  kubectl delete -f $T
  echo "### 4. contadores depois (a coleta é a cada 30 s)   $(date +%T)"; sleep 45; conta
} 2>&1 | tee d05-m5-$(hostname -s)-$(date +%F-%H%M).log
```

Confira as três caixas (e o *lixo eletrônico* do Hotmail) por volta do horário UTC do passo 3 menos 3 h. O "resolvido"
chega uns 5 min depois.

**M5-desfazer** (servidor `sabdiia01`, bash): volta a `correio.abdi.com.br:587` com senha. A revisão é a que o passo 1
imprimiu na linha "desfazer" (7, se nada mudou desde o N); o secret da senha não foi apagado.

```bash
helm history monitoring -n monitoring | tail -3 | cut -c1-100
helm rollback monitoring 7 -n monitoring --wait --timeout 10m
```

**Resultado (2026-11-17 17:50, [log](../logs-analysis/d05-m5-sabdiia01-2026-11-17-1750.log)):** revisão 7 sem edição fora
do Helm; revisão 8 `deployed`. A configuração nova foi carregada em 30 s, sem reiniciar o *pod*, com
`smtp.abdi.com.br:25` e `smtp_require_tls: false`. **Mas `smtp_auth_username` e `smtp_auth_password_file` continuaram
lá**: com `--reuse-values`, o `null` não apagou as chaves, que voltaram da revisão 7 (§9). **O log para logo depois de
criar a regra de teste** porque foi copiado antes do fim (usuário). O bloco terminou sozinho: no passo 0 do M5b, a regra
já não existia. O log do Alertmanager trazido pelo M5b mostra o envio do M5 recusado em todas as tentativas (2 a 16,
das 20:52:55 às 20:57:37 UTC) com `create SMTP client: 554 "Policy violation..."`.

### M5b — Tira a autenticação com `""` e repete o teste (servidor `sabdiia01`, bash)

Os *values* agora mandam `smtp_auth_username: ""` e `smtp_auth_password_file: ""`. Com `--reuse-values`, um valor vazio
substitui o da revisão anterior. Com o usuário vazio, o Alertmanager não autentica [F-060]. O passo 0 mostra o que o M5
deixou: se a regra de teste ainda existe, o bloco a apaga, e também mostra o log do Alertmanager dos últimos 40 min, que
cobre o envio do M5 com a configuração mista (porta 25 sem TLS, com usuário e senha). Envie antes (notebook, PowerShell):

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
$c = "C:\www\vllm-master\configs"
scp "$c\d05-alertmanager-email-values.yaml" "$c\d05-alerta-teste.yaml" "${u}@192.168.50.151:/home/utec/vllm-estudo/"
```

**Expectativa (escrita antes):** revisão 8 sem edição fora do Helm; revisão 9 `deployed`; configuração com
`smtp.abdi.com.br:25`, `smtp_require_tls: false` e **nenhuma** linha `smtp_auth_`. Se o servidor exigir autenticação
na porta 25, as falhas sobem e o log mostra a recusa. Se o *pod* não alcançar `smtp.abdi.com.br:25`, aparece o erro de
conexão. Se der certo, `notifications_total` de e-mail sobe 1 e as falhas não sobem.

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M5b: smtp.abdi.com.br:25, autenticação vazia"
  [ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este bloco é para sabdiia01"; exit 1; }
  NS=monitoring; REL=monitoring; V=d05-alertmanager-email-values.yaml; T=d05-alerta-teste.yaml
  P=alertmanager-monitoring-kube-prometheus-alertmanager-0; TS=$(date +%F-%H%M)
  for F in $V $T; do [ -f $F ] || { echo "ABORTA: $F ausente; envie os arquivos"; exit 1; }; done
  grep -q 'smtp_auth_username: ""' $V || { echo "ABORTA: $V antigo"; exit 1; }
  sha256sum $V $T
  B="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-prometheus:9090/proxy/api/v1"
  A="/api/v1/namespaces/monitoring/services/monitoring-kube-prometheus-alertmanager:9093/proxy"
  Q='%7B__name__%3D~%22alertmanager_notification.%2A%22%2Cintegration%3D%22email%22%7D'
  conta() { kubectl get --raw "$B/query?query=$Q" | python3 -c 'import json,sys
for r in json.load(sys.stdin)["data"]["result"]:
    m = r["metric"]
    if m["__name__"].endswith("_total") and (float(r["value"][1]) or not m.get("reason")):
        print(m["__name__"], m.get("reason", ""), r["value"][1])'; }
  smtp() { kubectl get --raw "$A/api/v2/status" | python3 -c 'import json,sys
for l in json.load(sys.stdin)["config"]["original"].splitlines():
    if l.strip().startswith("smtp_"): print(l)'; }
  echo "### 0. o que o M5 deixou   $(date +%T) = $(date -u +%T) UTC"
  kubectl get prometheusrule d05-alerta-teste -n vllms 2>&1
  kubectl delete -f $T --ignore-not-found
  kubectl logs -n $NS $P -c alertmanager --since=40m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls|dial|auth' | tail -15 | cut -c1-400
  ( umask 077; helm get values $REL -n $NS -o yaml > monitoring-values-antes-$TS.yaml )
  smtp; conta
  echo "### 1. edições fora do Helm? (AC-41)   $(date +%T)"
  ULT=$(helm history $REL -n $NS | awk '$0 ~ /deployed/ {print $1}' | tail -1)
  helm get manifest $REL -n $NS --revision $ULT > monitoring-manifest-rev$ULT.yaml
  D=$(kubectl diff -f monitoring-manifest-rev$ULT.yaml 2>&1 | grep -E '^[-+] ' \
    | grep -vE 'generation:|resourceVersion|creationTimestamp')
  [ -z "$D" ] || { echo "$D" | head -30; echo "ABORTA: há edição fora do Helm"; exit 1; }
  echo "revisão $ULT: nenhuma diferença; desfazer = helm rollback $REL $ULT -n $NS"
  echo "### 2. helm upgrade   $(date +%T)"
  REPO=https://prometheus-community.github.io/helm-charts
  helm upgrade $REL kube-prometheus-stack --repo $REPO \
    --version 91.3.0 -n $NS --reuse-values -f $V --wait --timeout 10m >/dev/null \
    || { echo "FALHOU o upgrade; pode ter aplicado parte (AC-41): traga o log"; exit 1; }
  helm history $REL -n $NS | tail -2 | cut -c1-100
  for i in $(seq 1 12); do
    kubectl get --raw "$A/api/v2/status" 2>/dev/null | grep -q 'smtp_auth_' || break; sleep 15; done
  echo "configuração nova após $(( (i-1)*15 )) s"
  smtp
  smtp | grep -q smtp_auth_ && { echo "ABORTA: a autenticação continua; teste não feito"; exit 1; }
  echo "### 3. teste   $(date +%T) = $(date -u +%T) UTC"
  kubectl apply -f $T
  for i in $(seq 1 16); do
    kubectl get --raw "$A/api/v2/alerts?filter=alertname%3D%22TesteEmail%22" \
      | grep -q '"state":"active"' && break; sleep 15; done
  echo "ativo às $(date -u +%T) UTC"; sleep 120
  kubectl logs -n $NS $P -c alertmanager --since=5m 2>&1 \
    | grep -iE 'error|warn|notify|smtp|email|tls|dial|auth' | tail -10 | cut -c1-400
  kubectl delete -f $T
  echo "### 4. contadores depois (a coleta é a cada 30 s)   $(date +%T)"; sleep 45; conta
  echo "== fim   $(date +%T)"
} 2>&1 | tee d05-m5b-$(hostname -s)-$(date +%F-%H%M).log
```

O bloco leva uns 6 min. Só copie o log depois da linha `== fim`. O desfazer é a linha "desfazer" do passo 1
(revisão 8: porta 25 com a autenticação antiga) ou o M5-desfazer (revisão 7: `correio.abdi.com.br:587`).

**Resultado (2026-11-17 17:57, [log](../logs-analysis/d05-m5b-sabdiia01-2026-11-17-1757.log)):** revisão 8 sem edição fora
do Helm; revisão 9 `deployed`. Em 30 s, a configuração carregada ficou sem nenhuma linha `smtp_auth_` (o `""` funcionou),
com `smtp.abdi.com.br:25` e `smtp_require_tls: false`. **O servidor de e-mail recusou todas as tentativas**, sem e com
autenticação: `create SMTP client: 554 "Policy violation. Email Session ID: {...}"`. Os contadores do Alertmanager para
e-mail ficaram assim: `requests_failed_total` 22 → 45, `notifications_failed_total{reason="other"}` 2 (as mensagens
do M5 e do M5b, abandonadas) e nenhuma entrega.

**Onde a recusa acontece** [F-060]: `create SMTP client` é o erro de `smtp.NewClient`, que só lê a saudação do
servidor logo depois de abrir a conexão. Antes dele não sai nenhum comando: nem `HELO`, nem autenticação, nem remetente.
O `554` é a resposta à conexão. A conexão TCP com `smtp.abdi.com.br:25` foi aberta (DNS e rota funcionam), e o servidor
**recusa o IP de origem** antes de qualquer conversa `[hipótese: regra de *relay*/conexão por IP]`. Nem TLS, nem senha,
nem remetente muda isso. O IP de origem é o do nó do *pod* do Alertmanager, hoje `sabdiia02`, 192.168.50.152, por
causa do NAT do Calico `[hipótese: como no dth, nib-dth em d05-consumidores.txt]`. O *pod* pode mudar de nó, então a
liberação precisa valer para os três nós: 192.168.50.150, .151 e .152.

**Estado depois do M5b: nenhum alerta sai por e-mail**, nem para o Hotmail. Para voltar a `correio.abdi.com.br:587`
enquanto a infraestrutura não libera o *relay*, use o M5-desfazer (revisão 7). Para quem administra o correio: conexões de
192.168.50.152 a `smtp.abdi.com.br:25` recusadas com `554 Policy violation`, de 20:52:55 a 21:00:13 UTC de 2026-11-17;
exemplos de Session ID `{6AFCBEA7-10-727CAB83-F5E0D12D}` e `{6AFCC05D-7A-89F62849-DD9FFB34}`.


### M-desfazer — Volta o Alertmanager ao `'null'` (servidor `sabdiia01`, bash)

```bash
mkdir -p /home/utec/vllm-estudo && cd /home/utec/vllm-estudo
{ echo "== $(hostname -s)  $(date -Is)  D-05 M-desfazer"
  NS=monitoring; REL=monitoring
  # revisão 3 = P1b (disco local), a última sem e-mail; M, M3 e M4 criaram as revisões 4, 5 e 6
  helm history $REL -n $NS | tail -5 | cut -c1-100
  echo "rollback para a revisão 3"
  helm rollback $REL 3 -n $NS --wait --timeout 10m \
    || { echo "FALHOU o rollback"; exit 1; }
  kubectl delete secret d05-alertmanager-smtp -n $NS --ignore-not-found
  helm history $REL -n $NS | tail -2 | cut -c1-100
} 2>&1 | tee d05-m-desfazer-$(hostname -s)-$(date +%F-%H%M).log
```

## Trazer os logs (notebook, PowerShell)

```powershell
$u = Read-Host "Usuário com que você entra no sabdiia01"
scp "${u}@192.168.50.151:/home/utec/vllm-estudo/d05-[op]*.log" C:\www\vllm-master\logs-analysis\
# o log do P0 fica em sabdiia03:
scp "${u}@192.168.50.150:/home/utec/vllm-estudo/d05-p0-*.log" C:\www\vllm-master\logs-analysis\
```
