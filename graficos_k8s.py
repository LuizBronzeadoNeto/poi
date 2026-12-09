#!/usr/bin/env python3
"""Gera gráficos por execução e comparações de cenários a partir do coletor."""
import argparse
import csv
from collections import defaultdict
from pathlib import Path
import matplotlib.pyplot as plt

SERIES = [
    ("cpu_uso_m", "Uso de CPU dos Pods", "CPU (millicores)", "uso_cpu.png"),
    ("memoria_uso_mib", "Uso de memória dos Pods", "Memória (MiB)", "uso_memoria.png"),
    ("pods_ativos", "Pods em execução", "Quantidade de Pods", "pods.png"),
    ("cpu_requests_m", "CPU solicitada pelos Pods", "CPU solicitada (millicores)", "requests_cpu.png"),
    ("memoria_requests_mib", "Memória solicitada pelos Pods", "Memória solicitada (MiB)", "requests_memoria.png"),
    ("vpa_cpu_alvo_m", "Recomendação de CPU do VPA", "CPU recomendada (millicores)", "vpa_cpu.png"),
    ("vpa_memoria_alvo_mib", "Recomendação de memória do VPA", "Memória recomendada (MiB)", "vpa_memoria.png"),
]
COMPARACOES = [
    ("vazao_rps", "Vazão por cenário", "Requisições/segundo", "comparacao_vazao.png"),
    ("latencia_media_ms", "Latência média por cenário", "Latência (ms)", "comparacao_latencia_media.png"),
    ("latencia_p95_ms", "Latência p95 por cenário", "Latência (ms)", "comparacao_latencia_p95.png"),
    ("falhas", "Falhas por cenário", "Requisições com falha", "comparacao_falhas.png"),
]

def ler_csv(path):
    with path.open(newline="", encoding="utf-8") as f:
        return list(csv.DictReader(f))

def fnum(v):
    try:
        return float(v)
    except (ValueError, TypeError):
        return None

def makeplot(xs, ys, title, ylabel, output):
    fig, ax = plt.subplots(figsize=(9, 5))
    ax.plot(xs, ys, marker="o", linewidth=1.8)
    ax.set(title=title, xlabel="Segundos desde o início do teste", ylabel=ylabel)
    ax.grid(True, alpha=0.3)
    fig.tight_layout()
    fig.savefig(output, dpi=140)
    plt.close(fig)

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--results", default="resultados-k8s")
    args = p.parse_args()
    root = Path(args.results)
    files = list(root.glob("*/*/c*/amostras.csv"))
    for f in files:
        rows = ler_csv(f)
        for key, title, ylabel, filename in SERIES:
            xy = [(fnum(r.get("segundos")), fnum(r.get(key))) for r in rows]
            xy = [(x, y) for x, y in xy if x is not None and y is not None]
            if xy:
                makeplot([x for x, _ in xy], [y for _, y in xy],
                         f"{title} — {f.parent.parent.parent.name} / {f.parent.parent.name}",
                         ylabel, f.parent / filename)

    summary = root / "resumo.csv"
    if summary.exists():
        rows = ler_csv(summary)
        for app in sorted({r["aplicacao"] for r in rows}):
            output = root / "graficos-comparativos" / app
            output.mkdir(parents=True, exist_ok=True)
            app_rows = [r for r in rows if r["aplicacao"] == app and r.get("ab_exit_code") == "0"]
            scenarios = sorted({r["cenario"] for r in app_rows})
            for key, title, ylabel, filename in COMPARACOES:
                fig, ax = plt.subplots(figsize=(9, 5))
                any_data = False
                for scenario in scenarios:
                    groups = defaultdict(list)
                    for r in app_rows:
                        if r["cenario"] == scenario and fnum(r.get(key)) is not None:
                            groups[int(r["clientes"])].append(float(r[key]))
                    if groups:
                        clients = sorted(groups)
                        avg = [sum(groups[c]) / len(groups[c]) for c in clients]
                        ax.plot(clients, avg, marker="o", label=scenario)
                        any_data = True
                if any_data:
                    ax.set(title=f"{title} — {app}", xlabel="Clientes simultâneos", ylabel=ylabel)
                    ax.set_xticks(sorted({int(r["clientes"]) for r in app_rows}))
                    ax.grid(True, alpha=0.3)
                    ax.legend()
                    fig.tight_layout()
                    fig.savefig(output / filename, dpi=140)
                plt.close(fig)
    print(f"Gráficos gerados a partir de {len(files)} execuções. Pasta: {root}")

if __name__ == "__main__":
    main()
