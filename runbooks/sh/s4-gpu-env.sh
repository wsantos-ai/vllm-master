#!/bin/bash
# S4 de runbooks/teste-separacao-gpu-01.md: NVIDIA_VISIBLE_DEVICES dá GPU a um pod que não pediu nvidia.com/gpu?
# Onde: sabdiia01, bash com kubectl. Uso (em /home/utec/vllm-estudo):
#   bash -n s4-gpu-env.sh && ( source ./s4-gpu-env.sh ) 2>&1 | tee s4-gpu-env-$(hostname -s)-$(date +%F-%H%M).log
# "source" num subshell, não "bash s4-gpu-env.sh": rodado como processo novo, o kubectl perdeu o acesso ao cluster
#   (localhost:8080, 2026-12-04 18:02), porque o que o liga ao cluster no shell interativo não passa para ele.
# Cria 2 pods de teste em vllms (rótulo teste=s4-env), sem GPU pedida, que só listam as placas; apaga no fim.
# Desfazer: kubectl delete pod -n vllms -l teste=s4-env
# Autorização: administrador, 2026-11-10 (mudança no ambiente sem restrição).

echo "== $(hostname -s)  $(date -Is)  S4: NVIDIA_VISIBLE_DEVICES vale sem pedir GPU?"
[ "$(hostname -s)" = sabdiia01 ] || { echo "ABORTA: este script é para sabdiia01"; exit 1; }
echo "usuario: $(whoami); kubectl: $(type kubectl 2>&1 | head -1); KUBECONFIG=${KUBECONFIG:-<vazio>}"
ls -l "$HOME/.kube/config" 2>&1
kubectl get --raw /readyz >/dev/null 2>&1 || {
  echo "ABORTA: kubectl não alcança o cluster com o usuário $(whoami)."
  echo "Rode no mesmo usuário dos blocos que funcionaram (ex.: depois de sudo -i)."; exit 1; }

echo "### 0. sobras de uma execucao anterior (apaga)"
kubectl get pods -n vllms -l teste=s4-env
kubectl delete pod -n vllms -l teste=s4-env --grace-period=1 --ignore-not-found

sonda() {  # $1 nome do pod, $2 valor de NVIDIA_VISIBLE_DEVICES
  kubectl apply -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: vllms
  labels: {decisao: d-05, teste: s4-env}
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
      echo "dispositivos:"; ls /dev | grep -i nvidia
      nvidia-smi -L
      echo "env=\$NVIDIA_VISIBLE_DEVICES"
    env:
    - {name: NVIDIA_VISIBLE_DEVICES, value: "$2"}
EOF
}

echo "### 1. sondas sem nvidia.com/gpu"
sonda s4-all all
sonda s4-v100s GPU-4f028498-72a8-3f68-fe71-21aa6cc0c16a
sleep 25
for p in s4-all s4-v100s; do
  echo "--- $p"
  kubectl get pod -n vllms "$p" -o jsonpath='{.status.phase}{"\n"}'
  kubectl logs -n vllms "$p" 2>&1 | head -12
done
kubectl delete pod -n vllms -l teste=s4-env --grace-period=1

echo "### 2. alocacao registrada pelo kubelet (pod UID -> GPU)"
kubectl get pods -n vllms --field-selector spec.nodeName=sabdiia01 \
  -o custom-columns='POD:.metadata.name,UID:.metadata.uid'
CK=/var/lib/kubelet/device-plugins/kubelet_internal_checkpoint
if sudo -n true 2>/dev/null; then
  sudo cat "$CK" | grep -oE '"PodUID":"[^"]+"|"ResourceName":"[^"]+"|GPU-[0-9a-f-]+'
else
  echo "sem sudo sem senha: secao 2 precisa de root (rode: sudo cat $CK)"
fi

echo "### 3. dispositivos dentro do TEI"
for p in $(kubectl get pods -n vllms -l app=embeddings -o name); do
  echo "--- $p"
  kubectl exec -n vllms "${p#pod/}" -- sh -c 'ls /dev | grep -i nvidia; echo env=$NVIDIA_VISIBLE_DEVICES'
done

echo "### 4. depois: nenhuma sonda"
kubectl get pods -n vllms -l teste=s4-env
