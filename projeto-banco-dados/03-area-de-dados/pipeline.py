"""
PROJETO 3 - Orquestrador do pipeline de dados
---------------------------------------------
Faz o papel de uma ferramenta de orquestração (Airflow, por exemplo),
mas simplificado:

  1. EXTRAÇÃO   - lê o CSV cru da pasta dados/
  2. INGESTÃO   - abre um lote e carrega o arquivo na camada BRONZE (COPY)
  3. TRANSFORM. - chama CALL controle.sp_executar_pipeline() (bronze -> prata -> ouro)
  4. QUALIDADE  - roda controle.fn_checagens_qualidade() e mostra o resultado
  5. ENTREGA    - exporta as views da camada OURO para CSV e gera um
                  relatório HTML (saida/relatorio.html)

Pré-requisito: scripts 00, 01, 03 e 04 já executados no banco area_dados.
Uso:  python pipeline.py [caminho_do_csv]
"""
import csv
import html
import os
import sys
from datetime import datetime
from pathlib import Path

import psycopg2

PASTA = Path(__file__).parent
SAIDA = PASTA / "saida"
CONEXAO = dict(host=os.getenv("DB_HOST", "localhost"), port=os.getenv("DB_PORT", "5432"),
               user=os.getenv("DB_USER", "postgres"), password=os.getenv("DB_PASSWORD", "postgres"),
               dbname=os.getenv("DB_AREA_DADOS", "area_dados"))
VIEWS_OURO = ["mv_painel_executivo", "mv_ranking_transportadoras", "vw_kpi_transportadora",
              "vw_desempenho_regiao", "vw_evolucao_mensal", "vw_clientes_em_risco",
              "vw_qualidade_dados"]
COLUNAS_CSV = ["id_pedido", "cliente", "cidade", "uf", "data_pedido", "data_prevista",
               "data_entrega", "transportadora", "valor_frete", "status", "avaliacao"]


def etapa(n, texto):
    print(f"\n[{n}/5] {texto}")


def consultar(cur, q):
    cur.execute(q)
    return [d.name for d in cur.description], cur.fetchall()


def main():
    arquivo = Path(sys.argv[1]) if len(sys.argv) > 1 else PASTA / "dados" / "entregas_raw.csv"
    conn = psycopg2.connect(**CONEXAO)
    conn.autocommit = False
    cur = conn.cursor()
    # mostra os RAISE NOTICE da procedure no terminal
    conn.notices.clear()

    etapa(1, f"Extração: {arquivo.name}")
    with open(arquivo, encoding="utf-8") as f:
        cabecalho = f.readline().strip().split(";")
    if cabecalho != COLUNAS_CSV:
        sys.exit(f"Layout inesperado no arquivo: {cabecalho}")
    print(f"     layout OK ({len(cabecalho)} colunas)")

    etapa(2, "Ingestão na camada BRONZE")
    try:
        cur.execute("INSERT INTO controle.lote (descricao) VALUES (%s) RETURNING id_lote",
                    (f"Carga do arquivo {arquivo.name} em {datetime.now():%d/%m/%Y %H:%M}",))
        lote = cur.fetchone()[0]
        cur.execute("""CREATE TEMP TABLE tmp_csv (LIKE bronze.entregas_raw INCLUDING DEFAULTS)
                       ON COMMIT DROP""")
        with open(arquivo, encoding="utf-8") as f:
            cur.copy_expert(f"""COPY tmp_csv ({', '.join(COLUNAS_CSV)})
                               FROM STDIN WITH (FORMAT csv, DELIMITER ';', HEADER true)""", f)
        # INSERT a partir da temporária para o trigger de lote rodar na bronze
        cur.execute(f"""INSERT INTO bronze.entregas_raw ({', '.join(COLUNAS_CSV)}, arquivo_origem, id_lote)
                        SELECT {', '.join(COLUNAS_CSV)}, %s, %s FROM tmp_csv""",
                    (arquivo.name, lote))
        print(f"     lote {lote}: {cur.rowcount} linhas gravadas em bronze.entregas_raw")

        etapa(3, "Transformação BRONZE -> PRATA -> OURO")
        cur.execute("CALL controle.sp_executar_pipeline()")
        for n in conn.notices:
            print("     " + n.strip().replace("NOTICE:  ", ""))
        conn.commit()
    except Exception:
        conn.rollback()          # nada fica pela metade
        raise

    etapa(4, "Checagens de qualidade")
    _, checagens = consultar(cur, "SELECT * FROM controle.fn_checagens_qualidade()")
    for nome, resultado, situacao in checagens:
        print(f"     [{situacao:^6}] {nome}: {resultado}")

    etapa(5, "Entrega da camada OURO")
    SAIDA.mkdir(exist_ok=True)
    tabelas = {}
    for v in VIEWS_OURO:
        cols, linhas = consultar(cur, f"SELECT * FROM ouro.{v}")
        tabelas[v] = (cols, linhas)
        with open(SAIDA / f"{v}.csv", "w", newline="", encoding="utf-8-sig") as f:
            w = csv.writer(f, delimiter=";")
            w.writerow(cols)
            w.writerows(linhas)
    _, log = consultar(cur, """SELECT id_lote, etapa, linhas_lidas, linhas_ok, linhas_erro,
                                      to_char(inicio, 'DD/MM HH24:MI:SS'), duracao
                                 FROM controle.log_execucao ORDER BY id_log DESC LIMIT 10""")
    gerar_html(tabelas, checagens, log)
    print(f"     CSVs e relatorio.html gravados em {SAIDA}")
    conn.close()


# ---------------------------------------------------------------------
# Relatório HTML (sem dependências externas)
# ---------------------------------------------------------------------
def barras(linhas, idx_rotulo, idx_valor, sufixo="", maximo=None):
    maximo = maximo or max(float(l[idx_valor] or 0) for l in linhas) or 1
    out = []
    for l in sorted(linhas, key=lambda x: float(x[idx_valor] or 0), reverse=True):
        v = float(l[idx_valor] or 0)
        out.append(f"""<div class="barra"><span class="rot">{html.escape(str(l[idx_rotulo]))}</span>
          <span class="trilho"><span class="valor" style="width:{v / maximo * 100:.1f}%"></span></span>
          <span class="num">{v:,.1f}{sufixo}</span></div>""")
    return "\n".join(out)


def tabela_html(cols, linhas):
    cab = "".join(f"<th>{html.escape(c)}</th>" for c in cols)
    corpo = "".join("<tr>" + "".join(f"<td>{html.escape('' if v is None else str(v))}</td>"
                                     for v in l) + "</tr>" for l in linhas)
    return f"<table><thead><tr>{cab}</tr></thead><tbody>{corpo}</tbody></table>"


def gerar_html(t, checagens, log):
    painel_cols, painel = t["mv_painel_executivo"]
    p = dict(zip(painel_cols, painel[0]))
    kpi_cols, kpi = t["vw_kpi_transportadora"]
    reg_cols, reg = t["vw_desempenho_regiao"]
    cards = [("Pedidos", f"{p['total_pedidos']:,}".replace(",", ".")),
             ("Entregues no prazo", f"{p['pct_no_prazo']}%"),
             ("Média de dias", p["media_dias_entrega"]),
             ("Nota média", p["nota_media"]),
             ("Receita de frete", f"R$ {p['receita_frete']:,.2f}".replace(",", "X").replace(".", ",").replace("X", ".")),
             ("Registros rejeitados", p["registros_rejeitados"])]
    doc = f"""<!doctype html><html lang="pt-br"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Painel de Entregas</title>
<style>
 :root {{ --fundo:#f4f6f9; --card:#fff; --texto:#1f2d3d; --sec:#6b7785; --cor:#2563eb; --borda:#e3e7ed; }}
 @media (prefers-color-scheme: dark) {{ :root {{ --fundo:#14181f; --card:#1d232c; --texto:#e6e9ee; --sec:#9aa5b1; --cor:#60a5fa; --borda:#2c3440; }} }}
 body {{ font-family: system-ui, sans-serif; background:var(--fundo); color:var(--texto); margin:0; padding:24px 16px; }}
 main {{ max-width:1100px; margin:auto; }}
 h1 {{ margin:0 0 4px }} .sub {{ color:var(--sec); margin-bottom:20px }}
 .grid {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(160px,1fr)); gap:12px; }}
 .card {{ background:var(--card); border:1px solid var(--borda); border-radius:10px; padding:16px; }}
 .card .rotulo {{ color:var(--sec); font-size:.8rem; text-transform:uppercase }} .card .v {{ font-size:1.6rem; font-weight:700 }}
 section {{ background:var(--card); border:1px solid var(--borda); border-radius:10px; padding:16px; margin-top:16px; overflow-x:auto }}
 .duas {{ display:grid; grid-template-columns:repeat(auto-fit,minmax(min(100%,440px),1fr)); gap:16px }} .duas section {{ margin-top:16px }}
 .barra {{ display:flex; align-items:center; gap:8px; margin:6px 0 }} .rot {{ width:130px; font-size:.9rem }}
 .trilho {{ flex:1; background:var(--borda); border-radius:4px; height:14px }} .valor {{ display:block; height:100%; background:var(--cor); border-radius:4px }}
 .num {{ width:60px; text-align:right; font-variant-numeric:tabular-nums }}
 table {{ border-collapse:collapse; width:100%; font-size:.85rem }} th,td {{ padding:6px 8px; border-bottom:1px solid var(--borda); text-align:left; white-space:nowrap }}
 .OK {{ color:#16a34a; font-weight:700 }} .ALERTA {{ color:#d97706; font-weight:700 }} .ERRO {{ color:#dc2626; font-weight:700 }}
</style></head><body><main>
<h1>Painel de Entregas</h1>
<div class="sub">Camada OURO do pipeline · atualizado em {datetime.now():%d/%m/%Y %H:%M}</div>
<div class="grid">{''.join(f'<div class="card"><div class="rotulo">{r}</div><div class="v">{v}</div></div>' for r, v in cards)}</div>
<div class="duas">
 <section><h3>% entregue no prazo por transportadora</h3>{barras(kpi, 0, kpi_cols.index('pct_no_prazo'), '%', 100)}</section>
 <section><h3>Nota média por transportadora</h3>{barras(kpi, 0, kpi_cols.index('nota_media'), '', 5)}</section>
 <section><h3>% de atraso por UF</h3>{barras(reg, 1, reg_cols.index('pct_atraso'), '%')}</section>
 <section><h3>Qualidade dos dados (rejeições por motivo)</h3>{barras(t['vw_qualidade_dados'][1], 0, 1)}</section>
</div>
<section><h3>Ranking de transportadoras</h3>{tabela_html(*t['mv_ranking_transportadoras'])}</section>
<section><h3>Evolução mensal</h3>{tabela_html(*t['vw_evolucao_mensal'])}</section>
<section><h3>Clientes em risco</h3>{tabela_html(*t['vw_clientes_em_risco'])}</section>
<section><h3>Checagens de qualidade</h3><table><tr><th>Checagem</th><th>Resultado</th><th>Situação</th></tr>
 {''.join(f'<tr><td>{html.escape(a)}</td><td>{html.escape(b)}</td><td class="{c}">{c}</td></tr>' for a, b, c in checagens)}</table></section>
<section><h3>Log de execução</h3>{tabela_html(['lote','etapa','lidas','ok','erro','início','duração'], log)}</section>
</main></body></html>"""
    (SAIDA / "relatorio.html").write_text(doc, encoding="utf-8")


if __name__ == "__main__":
    main()
