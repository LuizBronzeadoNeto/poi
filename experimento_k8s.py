#!/usr/bin/env python3
"""Executa ApacheBench e registra métricas Kubernetes (Metrics Server, Deployment, HPA, VPA)."""
import argparse
import csv
import json
import re
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from decimal import Decimal, InvalidOperation
from pathlib import Path

APPS = {
    "cpu": ("http://192.168.49.2:30001/", "GET"),
    "memory": ("http://192.168.49.2:30002/?mb=50&hold_ms=500", "GET"),
    "io": ("http://192.168.49.2:30003/io", "POST"),
}
CAMPOS = [
    "timestamp_utc", "segundos", "aplicacao", "cenario", "clientes",
    "replicas_desejadas", "replicas_prontas", "pods_ativos",
    "cpu_uso_m", "memoria_uso_mib", "cpu_requests_m", "memoria_requests_mib",
    "hpa_cpu_util_pct", "hpa_memoria_util_pct", "vpa_cpu_alvo_m", "vpa_memoria_alvo_mib",
    "erro_coleta",
]
RESUMO_CAMPOS = [
    "timestamp_utc", "aplicacao", "cenario", "clientes", "duracao_planejada_s",
    "duracao_ab_s", "requisicoes_concluidas", "vazao_rps", "latencia_media_ms",
    "latencia_p95_ms", "falhas", "respostas_nao_2xx", "ab_exit_code",
    "replicas_max_observadas", "cpu_requests_final_m", "memoria_requests_final_mib",
    "pasta",
]


def kubectl_json(*args, required=False):
    proc = subprocess.run(["kubectl", *args], text=True, capture_output=True, timeout=20)
    if proc.returncode != 0:
        if required:
            raise RuntimeError(f"kubectl {' '.join(args)}: {proc.stderr.strip()}")
        return None
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError:
        if required:
            raise
        return None


def cpu_m(value):
    if value is None:
        return None
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)(n|u|m)?", str(value))
    if not match:
        return None
    x = Decimal(match.group(1))
    scale = {None: Decimal(1000), "m": Decimal(1), "u": Decimal("0.001"), "n": Decimal("0.000001")}
    return float(x * scale[match.group(2)])


def mem_mib(value):
    if value is None:
        return None
    match = re.fullmatch(r"([0-9]+(?:\.[0-9]+)?)([A-Za-z]+)?", str(value))
    if not match:
        return None
    x = Decimal(match.group(1))
    unit = match.group(2) or ""
    factors = {
        "": Decimal(1), "Ki": Decimal(1024), "Mi": Decimal(1024) ** 2,
        "Gi": Decimal(1024) ** 3, "Ti": Decimal(1024) ** 4,
        "K": Decimal(1000), "M": Decimal(1000) ** 2,
        "G": Decimal(1000) ** 3,
    }
    if unit not in factors:
        return None
    return float(x * factors[unit] / (Decimal(1024) ** 2))


def soma_numerica(values):
    nums = [x for x in values if x is not None]
    return round(sum(nums), 3) if nums else None


def coletar(app, scenario, clients, namespace, started):
    row = {key: "" for key in CAMPOS}
    row.update({
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "segundos": round(time.monotonic() - started, 1),
        "aplicacao": app, "cenario": scenario, "clientes": clients,
    })
    erros = []
    pods = kubectl_json("get", "pods", "-n", namespace, "-l", f"app={app}", "-o", "json")
    if pods is None:
        erros.append("pods_indisponiveis")
    else:
        ativos = [p for p in pods.get("items", []) if p.get("status", {}).get("phase") == "Running"
                  and not p.get("metadata", {}).get("deletionTimestamp")]
        row["pods_ativos"] = len(ativos)
        row["cpu_requests_m"] = soma_numerica(cpu_m(c.get("resources", {}).get("requests", {}).get("cpu"))
                 for p in ativos for c in p.get("spec", {}).get("containers", []))
        row["memoria_requests_mib"] = soma_numerica(mem_mib(c.get("resources", {}).get("requests", {}).get("memory"))
                 for p in ativos for c in p.get("spec", {}).get("containers", []))
        metrics = kubectl_json("get", "--raw", f"/apis/metrics.k8s.io/v1beta1/namespaces/{namespace}/pods")
        if metrics is None:
            erros.append("metrics_server_indisponivel")
        else:
            nomes = {p["metadata"]["name"] for p in ativos}
            containers = [c for p in metrics.get("items", []) if p.get("metadata", {}).get("name") in nomes
                          for c in p.get("containers", [])]
            row["cpu_uso_m"] = soma_numerica(cpu_m(c.get("usage", {}).get("cpu")) for c in containers)
            row["memoria_uso_mib"] = soma_numerica(mem_mib(c.get("usage", {}).get("memory")) for c in containers)
            if not containers:
                erros.append("sem_metricas_dos_pods")

    dep = kubectl_json("get", "deployment", app, "-n", namespace, "-o", "json")
    if dep is not None:
        row["replicas_desejadas"] = dep.get("spec", {}).get("replicas", "")
        row["replicas_prontas"] = dep.get("status", {}).get("readyReplicas", 0)
    else:
        erros.append("deployment_indisponivel")

    hpa = kubectl_json("get", "hpa", f"{app}-hpa", "-n", namespace, "-o", "json")
    if hpa is not None:
        for metric in hpa.get("status", {}).get("currentMetrics", []):
            if metric.get("type") == "Resource":
                res = metric.get("resource", {})
                if res.get("name") == "cpu":
                    row["hpa_cpu_util_pct"] = res.get("current", {}).get("averageUtilization", "")
                elif res.get("name") == "memory":
                    row["hpa_memoria_util_pct"] = res.get("current", {}).get("averageUtilization", "")

    vpa = kubectl_json("get", "vpa", f"{app}-vpa", "-n", namespace, "-o", "json")
    if vpa is not None:
        recs = vpa.get("status", {}).get("recommendation", {}).get("containerRecommendations", [])
        rec = next((r for r in recs if r.get("containerName") == app), recs[0] if recs else {})
        target = rec.get("target", {})
        row["vpa_cpu_alvo_m"] = cpu_m(target.get("cpu")) or ""
        row["vpa_memoria_alvo_mib"] = mem_mib(target.get("memory")) or ""

    row["erro_coleta"] = ";".join(erros)
    return row


def monitorar(args, folder, stop, started, captured):
    path = folder / "amostras.csv"
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=CAMPOS)
        w.writeheader()
        while True:
            try:
                row = coletar(args.app, args.scenario, args.clients, args.namespace, started)
                w.writerow(row)
                f.flush()
                captured.append(row)
            except Exception as exc:
                print(f"Aviso: falha na coleta: {exc}", file=sys.stderr)
            if stop.wait(args.interval):
                break


def extrair(pattern, text, cast=float, default=""):
    m = re.search(pattern, text, re.MULTILINE)
    if not m:
        return default
    try:
        return cast(m.group(1))
    except (TypeError, ValueError, InvalidOperation):
        return default


def parse_ab(data):
    return {
        "duracao_ab_s": extrair(r"^Time taken for tests:\s*([\d.]+)", data),
        "requisicoes_concluidas": extrair(r"^Complete requests:\s*(\d+)", data, int),
        "vazao_rps": extrair(r"^Requests per second:\s*([\d.]+)", data),
        "latencia_media_ms": extrair(r"^Total:\s+\d+\s+([\d.]+)", data),
        "latencia_p95_ms": extrair(r"^\s*95%\s+([\d.]+)", data),
        "falhas": extrair(r"^Failed requests:\s*(\d+)", data, int, 0),
        "respostas_nao_2xx": extrair(r"^Non-2xx responses:\s*(\d+)", data, int, 0),
    }


def main():
    parser = argparse.ArgumentParser(description="Teste AB + amostragem de Pods/HPA/VPA em CSV")
    parser.add_argument("--app", choices=sorted(APPS), required=True)
    parser.add_argument("--scenario", required=True, help="baseline, hpa-1, hpa-2, vpa-1 ou vpa-2")
    parser.add_argument("--clients", type=int, default=5)
    parser.add_argument("--duration", type=int, default=90, help="segundos de carga")
    parser.add_argument("--interval", type=int, default=10, help="segundos entre amostras")
    parser.add_argument("--namespace", default="default")
    parser.add_argument("--results", default="resultados-k8s")
    args = parser.parse_args()
    if args.clients < 1 or args.duration < 1 or args.interval < 1:
        parser.error("clientes, duração e intervalo devem ser positivos")
    url, method = APPS[args.app]
    timestamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    folder = Path(args.results) / args.app / args.scenario / f"c{args.clients}_{timestamp}"
    folder.mkdir(parents=True, exist_ok=True)

    # Validação prévia para não criar arquivos que pareçam conter um teste válido.
    try:
        kubectl_json("get", "deployment", args.app, "-n", args.namespace, "-o", "json", required=True)
        kubectl_json("get", "--raw", f"/apis/metrics.k8s.io/v1beta1/namespaces/{args.namespace}/pods", required=True)
        subprocess.run(["ab", "-V"], capture_output=True, text=True, timeout=10, check=True)
    except (OSError, subprocess.SubprocessError, RuntimeError) as exc:
        sys.exit(f"Pré-requisito ausente: {exc}")

    ab_args = ["ab", "-r", "-l", "-s", "120", "-n", "1000000", "-t", str(args.duration), "-c", str(args.clients)]
    if method == "POST":
        ab_args.extend(["-m", "POST"])
    ab_args.append(url)

    started = time.monotonic()
    stop = threading.Event()
    captured = []
    thread = threading.Thread(target=monitorar, args=(args, folder, stop, started, captured), daemon=True)
    thread.start()
    print(f"Executando {args.app}/{args.scenario}: {args.clients} clientes por {args.duration}s; coleta a cada {args.interval}s")
    print(f"Endpoint: {url}")
    try:
        result = subprocess.run(ab_args, capture_output=True, text=True)
    finally:
        stop.set()
        thread.join(timeout=30)
    output = result.stdout + "\n" + result.stderr
    (folder / "apachebench.txt").write_text(output, encoding="utf-8")
    stats = parse_ab(output)
    cpu_last = next((r["cpu_requests_m"] for r in reversed(captured) if r["cpu_requests_m"] != ""), "")
    mem_last = next((r["memoria_requests_mib"] for r in reversed(captured) if r["memoria_requests_mib"] != ""), "")
    reps = [int(r["pods_ativos"]) for r in captured if r["pods_ativos"] != ""]
    summary = {
        "timestamp_utc": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "aplicacao": args.app, "cenario": args.scenario,
        "clientes": args.clients, "duracao_planejada_s": args.duration,
        **stats, "ab_exit_code": result.returncode,
        "replicas_max_observadas": max(reps) if reps else "",
        "cpu_requests_final_m": cpu_last, "memoria_requests_final_mib": mem_last,
        "pasta": str(folder),
    }
    path = Path(args.results) / "resumo.csv"
    with path.open("a", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=RESUMO_CAMPOS)
        if f.tell() == 0:
            w.writeheader()
        w.writerow(summary)
    print("\n".join(f"{k}: {summary[k]}" for k in ("vazao_rps", "latencia_media_ms", "latencia_p95_ms", "falhas", "replicas_max_observadas")))
    print(f"Arquivos salvos em: {folder}")
    print(f"Resumo geral: {path}")
    if result.returncode:
        sys.exit(f"ApacheBench retornou código {result.returncode}. Verifique {folder / 'apachebench.txt'}.")


if __name__ == "__main__":
    main()
