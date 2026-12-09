#!/bin/bash
set -uo pipefail
export LC_ALL=C

DIR=$(cd "$(dirname "$0")" && pwd)
K8S=$(cd "$DIR/../k8s" && pwd)
OUT=${OUT:-$DIR/resultados}

DURACAO=${DURACAO:-90}
PAUSA=${PAUSA:-15}
RESFRIAMENTO=${RESFRIAMENTO:-30}
INTERVALO=${INTERVALO:-5}
VPA_AQUECIMENTO=${VPA_AQUECIMENTO:-180}
VPA_TIMEOUT=${VPA_TIMEOUT:-600}
VPA_ESPERA_UPDATER=${VPA_ESPERA_UPDATER:-90}
FORCAR=${FORCAR:-0}

NIVEIS_cpu=${NIVEIS_CPU:-"5 10 20 40"}
NIVEIS_memory=${NIVEIS_MEMORY:-"5 10 20 40"}
NIVEIS_io=${NIVEIS_IO:-"1 5 10"}

APPS="cpu memory io"
POLITICAS="hpa-1 hpa-2 vpa-1 vpa-2"

RESUMO=$OUT/resumo.csv
SERIE=$OUT/serie.csv
CENARIOS=$OUT/cenarios.csv
EXECUCAO=$OUT/execucao.log
ESTADO=$OUT/.estado

H_RESUMO="cenario,app,mecanismo,politica,clientes,duracao_s,vazao_rps,latencia_media_ms,latencia_p50_ms,latencia_p95_ms,latencia_max_ms,completas,falhas,nao_2xx,pods_fim,cpu_request_m_fim,mem_request_mi_fim"
H_SERIE="cenario,epoch,t_s,fase,clientes,replicas_spec,replicas_prontas,pods,cpu_uso_m,mem_uso_mi,cpu_request_m,mem_request_mi,no_cpu_pct,no_mem_pct,hpa_desejadas,hpa_utilizacao_pct,vpa_alvo_cpu_m,vpa_alvo_mem_mi"
H_CENARIOS="cenario,app,mecanismo,politica,inicio,fim,vpa_alvo_cpu_m,vpa_alvo_mem_mi,vpa_aplicacao,status"

JQ_DEFS='
def qty: tostring | (first(capture("^(?<n>[0-9.]+(e[+-]?[0-9]+)?)(?<u>[a-zA-Z]*)$")) // {"n": "0", "u": ""});
def cpu_m: if . == null then 0 else qty | (.n | tonumber) * ({"": 1000, "m": 1, "u": 0.001, "n": 0.000001}[.u] // 0) end;
def mem_mi: if . == null then 0 else qty | (.n | tonumber) * ({"": 1, "m": 0.001, "k": 1e3, "Ki": 1024, "M": 1e6, "Mi": 1048576, "G": 1e9, "Gi": 1073741824}[.u] // 0) / 1048576 end;
def r2: . * 100 | floor / 100;
def vivos: [.items[] | select(.metadata.deletionTimestamp == null and .status.phase == "Running")];
'

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$EXECUCAO"
}

falha() {
  log "ERRO: $*"
  exit 1
}

url() {
  case $1 in
    cpu) echo "${URL_CPU:-http://$HOST:30001/}" ;;
    memory) echo "${URL_MEMORY:-http://$HOST:30002/?mb=50&hold_ms=500}" ;;
    io) echo "${URL_IO:-http://$HOST:30003/io}" ;;
  esac
}

niveis() {
  local v="NIVEIS_$1"
  echo "${!v}"
}

estado() {
  echo "$1,$2" > "$ESTADO.tmp" && mv "$ESTADO.tmp" "$ESTADO"
}

csv_init() {
  [ -f "$1" ] || echo "$2" > "$1"
  [ "$(head -n 1 "$1")" = "$2" ] || falha "$1 tem outro cabecalho; mova-o ou use OUT=outro_dir"
}

csv_limpar() {
  awk -F, -v c="$2" 'NR == 1 || $1 != c' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}

verificar() {
  local cmd
  for cmd in kubectl jq ab curl awk; do
    command -v "$cmd" > /dev/null || falha "comando '$cmd' nao encontrado"
  done
  kubectl get --raw /apis/metrics.k8s.io/v1beta1/nodes > /dev/null 2>&1 \
    || falha "metrics-server indisponivel (minikube addons enable metrics-server)"
  kubectl get crd verticalpodautoscalers.autoscaling.k8s.io > /dev/null 2>&1 \
    || falha "CRD da VPA nao instalada"
  kubectl -n kube-system get deploy vpa-recommender vpa-updater vpa-admission-controller > /dev/null 2>&1 \
    || falha "componentes da VPA (recommender, updater, admission-controller) nao encontrados em kube-system"
}

alocavel() {
  kubectl get nodes -o json | jq -r "$JQ_DEFS"'
    [(.items | map(.status.allocatable.cpu | cpu_m) | add),
     (.items | map(.status.allocatable.memory | mem_mi) | add)] | map(floor) | join(" ")'
}

amostrar() {
  local app=$1 cenario=$2 t0=$3
  local fase clientes agora dep pods met nos hpa vpa
  while :; do
    agora=$(date +%s)
    IFS=, read -r fase clientes < "$ESTADO" 2> /dev/null || { fase=desconhecida; clientes=0; }
    dep=$(kubectl get deploy "$app" -o json 2> /dev/null) || dep='{}'
    pods=$(kubectl get pods -l "app=$app" -o json 2> /dev/null) || pods='{"items":[]}'
    met=$(kubectl get --raw "/apis/metrics.k8s.io/v1beta1/namespaces/$NS/pods?labelSelector=app%3D$app" 2> /dev/null) || met='{"items":[]}'
    nos=$(kubectl get --raw /apis/metrics.k8s.io/v1beta1/nodes 2> /dev/null) || nos='{"items":[]}'
    hpa=$(kubectl get hpa "$app-hpa" -o json 2> /dev/null) || hpa='{}'
    vpa=$(kubectl get vpa "$app-vpa" -o json 2> /dev/null) || vpa='{}'
    printf '%s\n' "$dep" "$pods" "$met" "$nos" "$hpa" "$vpa" | jq -rs \
      --arg c "$cenario" --arg f "$fase" --arg cl "$clientes" \
      --argjson e "$agora" --argjson t0 "$t0" \
      --argjson acpu "$ALOC_CPU" --argjson amem "$ALOC_MEM" \
      "$JQ_DEFS"'
      . as [$d, $p, $m, $n, $h, $v]
      | ($p | vivos) as $pv
      | ($v.status.recommendation.containerRecommendations[0].target // {}) as $alvo
      | [$c, $e, ($e - $t0), $f, $cl,
         ($d.spec.replicas // ""), ($d.status.readyReplicas // 0), ($pv | length),
         ([$m.items[].containers[].usage.cpu | cpu_m] | add // 0 | r2),
         ([$m.items[].containers[].usage.memory | mem_mi] | add // 0 | r2),
         ([$pv[].spec.containers[0].resources.requests.cpu | cpu_m] | add // 0 | r2),
         ([$pv[].spec.containers[0].resources.requests.memory | mem_mi] | add // 0 | r2),
         ([$n.items[].usage.cpu | cpu_m] | add // 0 | . * 100 / $acpu | r2),
         ([$n.items[].usage.memory | mem_mi] | add // 0 | . * 100 / $amem | r2),
         ($h.status.desiredReplicas // ""),
         ($h.status.currentMetrics[0].resource.current.averageUtilization // ""),
         (if $alvo.cpu then $alvo.cpu | cpu_m | r2 else "" end),
         (if $alvo.memory then $alvo.memory | mem_mi | r2 else "" end)]
      | map(tostring) | join(",")' >> "$SERIE"
    sleep $(( INTERVALO - ($(date +%s) - agora) > 0 ? INTERVALO - ($(date +%s) - agora) : 0 ))
  done
}

requests_pods() {
  kubectl get pods -l "app=$1" -o json | jq -r "$JQ_DEFS"'
    vivos | [length,
      ([.[].spec.containers[0].resources.requests.cpu | cpu_m] | add // 0 | r2),
      ([.[].spec.containers[0].resources.requests.memory | mem_mi] | add // 0 | r2)]
    | map(tostring) | join(",")'
}

carga() {
  local app=$1 c=$2 dur=$3 saida=$4
  local args=(-l -r -s 60 -t "$dur" -c "$c")
  [ "$app" = io ] && args+=(-m POST)
  ab "${args[@]}" "$(url "$app")" > "$saida" 2>&1
}

resumir_ab() {
  awk '
    /^Requests per second:/ {vazao = $4}
    /^Total:/ {media = $3}
    $1 == "50%" {p50 = $2}
    $1 == "95%" {p95 = $2}
    $1 == "100%" {max = $2}
    /^Complete requests:/ {comp = $3}
    /^Failed requests:/ {falhas = $3}
    /^Non-2xx responses:/ {n2xx = $3}
    END {printf "%s,%s,%s,%s,%s,%s,%s,%s", vazao+0, media+0, p50+0, p95+0, max+0, comp+0, falhas+0, n2xx+0}
  ' "$1"
}

esperar_pods() {
  local app=$1 n=$2 limite=$((SECONDS + 300))
  until [ "$(kubectl get pods -l "app=$app" -o json | jq '.items | length')" = "$n" ] \
    && [ "$(kubectl get pods -l "app=$app" -o json | jq "$JQ_DEFS"'vivos | map(select(.status.containerStatuses[0].ready)) | length')" = "$n" ]; do
    (( SECONDS > limite )) && { log "aviso: $app nao chegou a $n pod(s) pronto(s) em 300s"; return 1; }
    sleep 3
  done
}

remover_politicas() {
  kubectl delete hpa "$1-hpa" --ignore-not-found > /dev/null
  kubectl delete vpa "$1-vpa" --ignore-not-found > /dev/null
}

resetar() {
  local app=$1
  log "$app: resetando (sem HPA/VPA, 1 replica, requests do manifesto)"
  remover_politicas "$app"
  kubectl apply -f "$K8S/$app.yaml" > /dev/null || falha "kubectl apply $app.yaml"
  kubectl scale deploy "$app" --replicas=1 > /dev/null
  kubectl rollout restart deploy "$app" > /dev/null
  kubectl rollout status deploy "$app" --timeout=300s > /dev/null || falha "rollout de $app nao concluiu"
  esperar_pods "$app" 1
  local metodo=(-X GET)
  [ "$app" = io ] && metodo=(-X POST)
  curl -fsS -m 60 -o /dev/null "${metodo[@]}" "$(url "$app")" || falha "$app inacessivel em $(url "$app")"
  sleep "$RESFRIAMENTO"
}

esperar_hpa() {
  local app=$1 limite=$((SECONDS + 180))
  until [ -n "$(kubectl get hpa "$app-hpa" -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2> /dev/null)" ]; do
    (( SECONDS > limite )) && { log "aviso: HPA de $app sem metricas apos 180s"; return 1; }
    sleep 5
  done
}

alvo_vpa() {
  kubectl get vpa "$1-vpa" -o json 2> /dev/null | jq -r "$JQ_DEFS"'
    .status.recommendation.containerRecommendations[0].target // empty
    | [(.cpu | cpu_m | r2), (.memory | mem_mi | r2)] | map(tostring) | join(",")'
}

vpa_aplicada() {
  [ "$(kubectl get pods -l "app=$1" -o json | jq "$JQ_DEFS"'vivos | map(select(.metadata.annotations.vpaUpdates)) | length')" -gt 0 ]
}

aquecer_vpa() {
  local app=$1 cenario=$2 dir=$3
  local c inicio=$SECONDS alvo=""
  c=$(niveis "$app" | awk '{print $(int((NF + 1) / 2))}')
  estado aquecimento "$c"
  log "$cenario: aquecendo com $c clientes ate a VPA recomendar (min ${VPA_AQUECIMENTO}s, max ${VPA_TIMEOUT}s)"
  while :; do
    carga "$app" "$c" 60 "$dir/ab-aquecimento.txt"
    alvo=$(alvo_vpa "$app")
    [ -n "$alvo" ] && (( SECONDS - inicio >= VPA_AQUECIMENTO )) && break
    (( SECONDS - inicio >= VPA_TIMEOUT )) && { log "aviso: $cenario sem recomendacao apos ${VPA_TIMEOUT}s"; break; }
  done
  VPA_ALVO=${alvo:-,}

  estado aplicacao 0
  local limite=$((SECONDS + VPA_ESPERA_UPDATER))
  VPA_APLICACAO=""
  while (( SECONDS < limite )); do
    vpa_aplicada "$app" && { VPA_APLICACAO=updater; break; }
    sleep 5
  done
  if [ -z "$VPA_APLICACAO" ]; then
    log "$cenario: updater nao recriou o pod em ${VPA_ESPERA_UPDATER}s; recriando via rollout restart"
    kubectl rollout restart deploy "$app" > /dev/null
    kubectl rollout status deploy "$app" --timeout=300s > /dev/null
    esperar_pods "$app" "$(kubectl get deploy "$app" -o jsonpath='{.spec.replicas}')"
    if vpa_aplicada "$app"; then VPA_APLICACAO=restart; else VPA_APLICACAO=nao_aplicada; fi
  fi
  log "$cenario: alvo VPA cpu_m,mem_mi=$VPA_ALVO aplicado via $VPA_APLICACAO; pods=$(requests_pods "$app")"
  sleep "$RESFRIAMENTO"
}

evidencias() {
  local app=$1 dir=$2
  {
    kubectl get deploy,pods,hpa -l "app=$app" -o wide 2> /dev/null
    kubectl get hpa "$app-hpa" -o wide 2> /dev/null
    kubectl describe hpa "$app-hpa" 2> /dev/null
    kubectl describe vpa "$app-vpa" 2> /dev/null
    kubectl describe deploy "$app"
    kubectl describe pods -l "app=$app"
  } > "$dir/describe.txt" 2>&1
  kubectl get events --sort-by=.lastTimestamp 2> /dev/null | grep -E "(^LAST|$app)" > "$dir/eventos.txt"
}

executar() {
  local cenario=$1
  local app=${cenario%%-*} politica=${cenario#*-}
  local mecanismo=${politica%-*}
  local arquivo="$K8S/$mecanismo/$cenario.yml"
  local dir="$OUT/logs/$cenario"
  local inicio fim c amostrador

  if [ "$FORCAR" != 1 ] && grep -q "^$cenario,.*,ok$" "$CENARIOS"; then
    log "$cenario: ja concluido, pulando (FORCAR=1 para refazer)"
    return
  fi
  for f in "$RESUMO" "$SERIE" "$CENARIOS"; do csv_limpar "$f" "$cenario"; done
  rm -rf "$dir" && mkdir -p "$dir"

  inicio=$(date +%s)
  log "===== $cenario ($arquivo) ====="
  resetar "$app"

  estado preparacao 0
  amostrar "$app" "$cenario" "$inicio" &
  amostrador=$!

  kubectl apply -f "$arquivo" > /dev/null || falha "kubectl apply $arquivo"
  VPA_ALVO=","
  VPA_APLICACAO=""
  if [ "$mecanismo" = hpa ]; then
    esperar_hpa "$app"
  else
    aquecer_vpa "$app" "$cenario" "$dir"
  fi

  for c in $(niveis "$app"); do
    estado carga "$c"
    log "$cenario: $c clientes por ${DURACAO}s"
    carga "$app" "$c" "$DURACAO" "$dir/ab-c$c.txt"
    local r
    r=$(resumir_ab "$dir/ab-c$c.txt")
    echo "$cenario,$app,$mecanismo,$politica,$c,$DURACAO,$r,$(requests_pods "$app")" >> "$RESUMO"
    log "$cenario: $c clientes -> vazao,media,p50,p95,max,completas,falhas,nao2xx = $r | pods,cpu_req,mem_req = $(requests_pods "$app")"
    estado pausa "$c"
    sleep "$PAUSA"
  done

  estado fim 0
  evidencias "$app" "$dir"
  kill "$amostrador" 2> /dev/null
  wait "$amostrador" 2> /dev/null
  fim=$(date +%s)
  echo "$cenario,$app,$mecanismo,$politica,$inicio,$fim,$VPA_ALVO,$VPA_APLICACAO,ok" >> "$CENARIOS"
  remover_politicas "$app"
  log "$cenario: concluido em $(( (fim - inicio) / 60 )) min"
}

encerrar() {
  trap - EXIT INT TERM
  kill $(jobs -p) 2> /dev/null
  wait 2> /dev/null
}

uso() {
  cat << EOF
Uso: $0 [cenario...]

Sem argumentos, executa todos: $(for a in $APPS; do for p in $POLITICAS; do printf '%s ' "$a-$p"; done; done)
Cenarios ja concluidos sao pulados (FORCAR=1 para refazer).

Variaveis: HOST URL_CPU URL_MEMORY URL_IO NS OUT DURACAO PAUSA RESFRIAMENTO INTERVALO
           NIVEIS_CPU NIVEIS_MEMORY NIVEIS_IO VPA_AQUECIMENTO VPA_TIMEOUT VPA_ESPERA_UPDATER FORCAR
EOF
}

main() {
  case ${1:-} in -h|--help) uso; exit 0 ;; esac

  local lista=("$@")
  if [ ${#lista[@]} -eq 0 ]; then
    for a in $APPS; do for p in $POLITICAS; do lista+=("$a-$p"); done; done
  fi
  local cenario
  for cenario in "${lista[@]}"; do
    [ -f "$K8S/$(echo "$cenario" | cut -d- -f2)/$cenario.yml" ] || { uso; echo; echo "cenario invalido: $cenario" >&2; exit 1; }
  done

  mkdir -p "$OUT/logs"
  verificar
  NS=${NS:-$(kubectl config view --minify -o jsonpath='{..namespace}')}
  NS=${NS:-default}
  HOST=${HOST:-$(minikube ip 2> /dev/null)}
  [ -n "$HOST" ] || [ -n "${URL_CPU:-}${URL_MEMORY:-}${URL_IO:-}" ] || falha "defina HOST (minikube ip falhou)"
  read -r ALOC_CPU ALOC_MEM <<< "$(alocavel)"
  csv_init "$RESUMO" "$H_RESUMO"
  csv_init "$SERIE" "$H_SERIE"
  csv_init "$CENARIOS" "$H_CENARIOS"

  trap encerrar EXIT
  trap 'log "interrompido"; exit 130' INT TERM

  log "inicio: ${#lista[@]} cenario(s), no com ${ALOC_CPU}m CPU / ${ALOC_MEM}Mi alocaveis, namespace $NS"
  for a in $APPS; do remover_politicas "$a"; done
  for cenario in "${lista[@]}"; do
    executar "$cenario"
  done
  log "fim. resultados em $OUT"
}

main "$@"
