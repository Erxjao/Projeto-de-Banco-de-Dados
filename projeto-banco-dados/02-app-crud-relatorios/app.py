"""
PROJETO 2 - CRUD + PESQUISA INTERATIVA (RELATÓRIO PERSONALIZADO)
-----------------------------------------------------------------
App web em Flask conectado ao PostgreSQL.

 - CRUD genérico: as telas são montadas lendo o information_schema,
   então qualquer tabela do banco loja_producao ganha listagem,
   busca, inclusão, edição e exclusão automaticamente.
 - Relatório personalizado: o usuário escolhe o banco (produção ou
   homologação/DW), a tabela ou VIEW, os campos, filtros, agregações
   e ordenação. O resultado pode ser exportado para CSV ou Excel.

Executar:  python app.py   ->  http://localhost:5000
"""
import csv
import io
import os
from datetime import datetime

import psycopg2
import psycopg2.extras
from flask import (Flask, Response, abort, flash, jsonify, redirect,
                   render_template, request, send_file, url_for)
from openpyxl import Workbook
from openpyxl.styles import Font, PatternFill
from psycopg2 import sql

app = Flask(__name__)
app.secret_key = os.getenv("SECRET_KEY", "projeto-banco-de-dados")

# ---------------------------------------------------------------------
# Configuração dos bancos (pode sobrescrever por variáveis de ambiente)
# ---------------------------------------------------------------------
BASE = dict(
    host=os.getenv("DB_HOST", "localhost"),
    port=os.getenv("DB_PORT", "5432"),
    user=os.getenv("DB_USER", "postgres"),
    password=os.getenv("DB_PASSWORD"),
)
BANCOS = {
    "producao":    {"nome": "Produção (loja_producao)",
                    "dbname": os.getenv("DB_PRODUCAO", "loja_producao"),
                    "schemas": ["public"]},
    "homologacao": {"nome": "Homologação / DW (loja_homologacao)",
                    "dbname": os.getenv("DB_HOMOLOGACAO", "loja_homologacao"),
                    "schemas": ["dw"]},
}
CRUD_DB = "producao"
OPERADORES = {"=": "=", "<>": "<>", ">": ">", ">=": ">=", "<": "<", "<=": "<=",
              "contem": "ILIKE", "comeca": "ILIKE", "nulo": "IS NULL",
              "nao_nulo": "IS NOT NULL"}
AGREGACOES = {"", "SUM", "AVG", "COUNT", "MIN", "MAX"}


def conectar(db_key=CRUD_DB):
    if db_key not in BANCOS:
        abort(404)
    return psycopg2.connect(dbname=BANCOS[db_key]["dbname"], **BASE)


def consultar(query, params=None, db_key=CRUD_DB):
    with conectar(db_key) as conn, conn.cursor(
            cursor_factory=psycopg2.extras.RealDictCursor) as cur:
        cur.execute(query, params)
        return cur.fetchall() if cur.description else []


# ---------------------------------------------------------------------
# Metadados (information_schema) - base de todo o app
# ---------------------------------------------------------------------
def listar_fontes(db_key, apenas_tabelas=False):
    """Tabelas e views disponíveis nos schemas configurados do banco."""
    tipos = ["BASE TABLE"] if apenas_tabelas else ["BASE TABLE", "VIEW"]
    linhas = consultar("""
        SELECT table_schema, table_name, table_type
          FROM information_schema.tables
         WHERE table_schema = ANY(%s) AND table_type = ANY(%s)
        UNION ALL
        SELECT schemaname, matviewname, 'MATERIALIZED VIEW'
          FROM pg_matviews
         WHERE schemaname = ANY(%s) AND NOT %s
         ORDER BY 3, 2""",
        (BANCOS[db_key]["schemas"], tipos, BANCOS[db_key]["schemas"], apenas_tabelas),
        db_key)
    return [{"schema": r["table_schema"], "nome": r["table_name"],
             "tipo": {"BASE TABLE": "Tabela", "VIEW": "View",
                      "MATERIALIZED VIEW": "View materializada"}[r["table_type"]]}
            for r in linhas]


def colunas_da_fonte(db_key, schema, tabela):
    """Colunas via pg_attribute (funciona para tabelas, views e materialized views)."""
    return consultar("""
        SELECT a.attname AS nome,
               format_type(a.atttypid, a.atttypmod) AS tipo,
               NOT a.attnotnull AS nulo,
               pg_get_expr(d.adbin, d.adrelid) AS padrao
          FROM pg_attribute a
          JOIN pg_class c     ON c.oid = a.attrelid
          JOIN pg_namespace n ON n.oid = c.relnamespace
          LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
         WHERE n.nspname = %s AND c.relname = %s AND a.attnum > 0 AND NOT a.attisdropped
         ORDER BY a.attnum""", (schema, tabela), db_key)


def chave_primaria(tabela, schema="public"):
    r = consultar("""
        SELECT kcu.column_name
          FROM information_schema.table_constraints tc
          JOIN information_schema.key_column_usage kcu
            ON kcu.constraint_name = tc.constraint_name AND kcu.table_schema = tc.table_schema
         WHERE tc.constraint_type = 'PRIMARY KEY' AND tc.table_schema = %s
           AND tc.table_name = %s""", (schema, tabela))
    return r[0]["column_name"] if r else None


def chaves_estrangeiras(tabela, schema="public"):
    """{coluna: (tabela_ref, coluna_ref)}"""
    r = consultar("""
        SELECT kcu.column_name, ccu.table_name AS ref_tabela, ccu.column_name AS ref_coluna
          FROM information_schema.table_constraints tc
          JOIN information_schema.key_column_usage kcu
            ON kcu.constraint_name = tc.constraint_name AND kcu.table_schema = tc.table_schema
          JOIN information_schema.constraint_column_usage ccu
            ON ccu.constraint_name = tc.constraint_name AND ccu.table_schema = tc.table_schema
         WHERE tc.constraint_type = 'FOREIGN KEY' AND tc.table_schema = %s
           AND tc.table_name = %s""", (schema, tabela))
    return {x["column_name"]: (x["ref_tabela"], x["ref_coluna"]) for x in r}


def opcoes_fk(ref_tabela, ref_coluna):
    """Lista (id, rótulo) para montar o <select> de chave estrangeira."""
    cols = colunas_da_fonte(CRUD_DB, "public", ref_tabela)
    rotulo = next((c["nome"] for c in cols
                   if c["nome"] in ("nome", "descricao")), None)
    rotulo_sql = (sql.SQL("{} || ' - ' || {}::text").format(
        sql.Identifier(ref_coluna), sql.Identifier(rotulo)) if rotulo
        else sql.SQL("{}::text").format(sql.Identifier(ref_coluna)))
    q = sql.SQL("SELECT {id} AS id, {rot} AS rotulo FROM {t} ORDER BY {id}").format(
        id=sql.Identifier(ref_coluna), rot=rotulo_sql, t=sql.Identifier(ref_tabela))
    with conectar() as conn, conn.cursor() as cur:
        cur.execute(q)
        return cur.fetchall()


def validar_tabela_crud(tabela):
    if tabela not in {f["nome"] for f in listar_fontes(CRUD_DB, apenas_tabelas=True)}:
        abort(404)


@app.context_processor
def menu():
    try:
        tabelas = [f["nome"] for f in listar_fontes(CRUD_DB, apenas_tabelas=True)]
    except psycopg2.Error:
        tabelas = []
    return {"menu_tabelas": tabelas}


# ---------------------------------------------------------------------
# Página inicial
# ---------------------------------------------------------------------
@app.route("/")
def inicio():
    contagens = []
    for t in listar_fontes(CRUD_DB, apenas_tabelas=True):
        q = sql.SQL("SELECT count(*) AS n FROM {}").format(sql.Identifier(t["nome"]))
        contagens.append((t["nome"], consultar(q)[0]["n"]))
    return render_template("inicio.html", contagens=contagens)


# ---------------------------------------------------------------------
# CRUD genérico
# ---------------------------------------------------------------------
@app.route("/crud/<tabela>")
def listar(tabela):
    validar_tabela_crud(tabela)
    pk = chave_primaria(tabela)
    cols = colunas_da_fonte(CRUD_DB, "public", tabela)
    busca = request.args.get("q", "").strip()
    pagina = max(int(request.args.get("p", 1)), 1)
    por_pagina = 20

    where, params = sql.SQL(""), []
    if busca:
        partes = [sql.SQL("{}::text ILIKE %s").format(sql.Identifier(c["nome"])) for c in cols]
        where = sql.SQL(" WHERE ") + sql.SQL(" OR ").join(partes)
        params = [f"%{busca}%"] * len(cols)

    total = consultar(sql.SQL("SELECT count(*) AS n FROM {}").format(
        sql.Identifier(tabela)) + where, params)[0]["n"]
    q = (sql.SQL("SELECT * FROM {}").format(sql.Identifier(tabela)) + where +
         sql.SQL(" ORDER BY {} DESC LIMIT %s OFFSET %s").format(sql.Identifier(pk)))
    linhas = consultar(q, params + [por_pagina, (pagina - 1) * por_pagina])
    return render_template("listar.html", tabela=tabela, pk=pk, colunas=cols,
                           linhas=linhas, busca=busca, pagina=pagina,
                           paginas=max((total + por_pagina - 1) // por_pagina, 1),
                           total=total)


def campos_formulario(tabela):
    pk = chave_primaria(tabela)
    fks = chaves_estrangeiras(tabela)
    campos = []
    for c in colunas_da_fonte(CRUD_DB, "public", tabela):
        if c["nome"] == pk and c["padrao"] and "nextval" in c["padrao"]:
            continue  # chave serial: o banco gera
        campo = dict(c)
        if c["nome"] in fks:
            campo["opcoes"] = opcoes_fk(*fks[c["nome"]])
        campos.append(campo)
    return pk, campos


def valores_do_form(campos):
    valores = {}
    for c in campos:
        v = request.form.get(c["nome"])
        if c["tipo"] == "boolean":
            v = c["nome"] in request.form
        elif v == "":
            v = None
        valores[c["nome"]] = v
    return valores


@app.route("/crud/<tabela>/novo", methods=["GET", "POST"])
def novo(tabela):
    validar_tabela_crud(tabela)
    pk, campos = campos_formulario(tabela)
    if request.method == "POST":
        valores = valores_do_form(campos)
        # Campos vazios com DEFAULT no banco são omitidos para o default valer
        valores = {k: v for k, v in valores.items()
                   if not (v is None and next(c for c in campos if c["nome"] == k)["padrao"])}
        q = sql.SQL("INSERT INTO {t} ({c}) VALUES ({v}) RETURNING {pk}").format(
            t=sql.Identifier(tabela),
            c=sql.SQL(", ").join(map(sql.Identifier, valores)),
            v=sql.SQL(", ").join(sql.Placeholder() * len(valores)),
            pk=sql.Identifier(pk))
        try:
            novo_id = consultar(q, list(valores.values()))[0][pk]
            flash(f"Registro {novo_id} incluído em {tabela}.", "success")
            return redirect(url_for("listar", tabela=tabela))
        except psycopg2.Error as e:
            flash(f"Erro do banco: {e.pgerror or e}", "danger")
    return render_template("form.html", tabela=tabela, campos=campos, registro=request.form,
                           titulo=f"Novo registro em {tabela}")


@app.route("/crud/<tabela>/<int:id_>/editar", methods=["GET", "POST"])
def editar(tabela, id_):
    validar_tabela_crud(tabela)
    pk, campos = campos_formulario(tabela)
    campos = [c for c in campos if c["nome"] != pk]
    if request.method == "POST":
        valores = valores_do_form(campos)
        q = sql.SQL("UPDATE {t} SET {s} WHERE {pk} = %s").format(
            t=sql.Identifier(tabela),
            s=sql.SQL(", ").join(sql.SQL("{} = %s").format(sql.Identifier(k)) for k in valores),
            pk=sql.Identifier(pk))
        try:
            consultar(q, list(valores.values()) + [id_])
            flash(f"Registro {id_} de {tabela} atualizado.", "success")
            return redirect(url_for("listar", tabela=tabela))
        except psycopg2.Error as e:
            flash(f"Erro do banco: {e.pgerror or e}", "danger")
            registro = request.form
    else:
        r = consultar(sql.SQL("SELECT * FROM {} WHERE {} = %s").format(
            sql.Identifier(tabela), sql.Identifier(pk)), [id_])
        if not r:
            abort(404)
        registro = r[0]
    return render_template("form.html", tabela=tabela, campos=campos, registro=registro,
                           titulo=f"Editar {tabela} #{id_}")


@app.route("/crud/<tabela>/<int:id_>/excluir", methods=["POST"])
def excluir(tabela, id_):
    validar_tabela_crud(tabela)
    pk = chave_primaria(tabela)
    try:
        consultar(sql.SQL("DELETE FROM {} WHERE {} = %s").format(
            sql.Identifier(tabela), sql.Identifier(pk)), [id_])
        flash(f"Registro {id_} excluído de {tabela}.", "success")
    except psycopg2.Error as e:
        flash(f"Não foi possível excluir: {e.pgerror or e}", "danger")
    return redirect(url_for("listar", tabela=tabela))


# ---------------------------------------------------------------------
# Relatório personalizado (pesquisa interativa)
# ---------------------------------------------------------------------
@app.route("/relatorios")
def relatorios():
    return render_template("relatorio.html", bancos=BANCOS, operadores=OPERADORES)


@app.route("/api/fontes/<db_key>")
def api_fontes(db_key):
    return jsonify(listar_fontes(db_key))


@app.route("/api/colunas/<db_key>/<schema>/<tabela>")
def api_colunas(db_key, schema, tabela):
    validar_fonte(db_key, schema, tabela)
    return jsonify([{"nome": c["nome"], "tipo": c["tipo"]}
                    for c in colunas_da_fonte(db_key, schema, tabela)])


def validar_fonte(db_key, schema, tabela):
    if db_key not in BANCOS:
        abort(404)
    if (schema, tabela) not in {(f["schema"], f["nome"]) for f in listar_fontes(db_key)}:
        abort(400, "Fonte inválida")


def montar_consulta(cfg):
    """Monta o SELECT a partir das escolhas do usuário.
    Nomes de tabela/coluna são validados contra o catálogo e entram
    como Identifier; valores entram como parâmetros (%s)."""
    db_key, schema, tabela = cfg["banco"], cfg["schema"], cfg["fonte"]
    validar_fonte(db_key, schema, tabela)
    validas = {c["nome"] for c in colunas_da_fonte(db_key, schema, tabela)}

    campos = [c for c in cfg.get("campos", []) if c.get("nome") in validas]
    if not campos:
        raise ValueError("Selecione pelo menos um campo.")

    select_itens, group_by, rotulos = [], [], []
    tem_agregacao = any(c.get("agg") for c in campos)
    for c in campos:
        agg = (c.get("agg") or "").upper()
        if agg not in AGREGACOES:
            raise ValueError("Agregação inválida")
        ident = sql.Identifier(c["nome"])
        if agg:
            alias = f"{agg.lower()}_{c['nome']}"
            select_itens.append(sql.SQL("{}({}) AS {}").format(sql.SQL(agg), ident,
                                                                sql.Identifier(alias)))
            rotulos.append(alias)
        else:
            select_itens.append(ident)
            rotulos.append(c["nome"])
            if tem_agregacao:
                group_by.append(ident)

    filtros, params = [], []
    for f in cfg.get("filtros", []):
        if f.get("campo") not in validas or f.get("op") not in OPERADORES:
            continue
        ident, op = sql.Identifier(f["campo"]), f["op"]
        if op in ("nulo", "nao_nulo"):
            filtros.append(sql.SQL("{} " + OPERADORES[op]).format(ident))
            continue
        valor = f.get("valor", "")
        if op in ("contem", "comeca"):
            filtros.append(sql.SQL("{}::text ILIKE %s").format(ident))
            params.append(f"%{valor}%" if op == "contem" else f"{valor}%")
        else:
            # o valor vai como literal sem tipo: o PostgreSQL converte para o tipo da coluna
            filtros.append(sql.SQL("{} {} %s").format(ident, sql.SQL(OPERADORES[op])))
            params.append(valor)

    q = sql.SQL("SELECT {} FROM {}.{}").format(sql.SQL(", ").join(select_itens),
                                              sql.Identifier(schema), sql.Identifier(tabela))
    if filtros:
        q += sql.SQL(" WHERE ") + sql.SQL(" AND ").join(filtros)
    if group_by:
        q += sql.SQL(" GROUP BY ") + sql.SQL(", ").join(group_by)

    ordem = cfg.get("ordem")
    if ordem in rotulos:
        direcao = sql.SQL("DESC" if cfg.get("direcao") == "DESC" else "ASC")
        q += sql.SQL(" ORDER BY {} {}").format(sql.Identifier(ordem), direcao)

    limite = cfg.get("limite")
    if limite:
        q += sql.SQL(" LIMIT %s")
        params.append(min(int(limite), 100000))
    return q, params


def executar_relatorio(cfg):
    q, params = montar_consulta(cfg)
    with conectar(cfg["banco"]) as conn, conn.cursor() as cur:
        cur.execute("SET TRANSACTION READ ONLY")        # relatório nunca altera dados
        texto_sql = cur.mogrify(q, params).decode()
        cur.execute(q, params)
        colunas = [d.name for d in cur.description]
        return colunas, cur.fetchall(), texto_sql


@app.route("/api/relatorio", methods=["POST"])
def api_relatorio():
    try:
        colunas, linhas, texto_sql = executar_relatorio(request.get_json())
    except (ValueError, psycopg2.Error) as e:
        return jsonify({"erro": str(e)}), 400
    return jsonify({"colunas": colunas, "sql": texto_sql, "total": len(linhas),
                    "linhas": [[_json(v) for v in l] for l in linhas[:1000]]})


def _json(v):
    if v is None or isinstance(v, (int, float, str, bool)):
        return v
    return str(v)


@app.route("/exportar/<formato>", methods=["POST"])
def exportar(formato):
    import json
    cfg = json.loads(request.form["config"])
    try:
        colunas, linhas, _ = executar_relatorio(cfg)
    except (ValueError, psycopg2.Error) as e:
        return Response(f"Erro: {e}", status=400)
    nome = f"relatorio_{cfg['fonte']}_{datetime.now():%Y%m%d_%H%M%S}"

    if formato == "csv":
        buf = io.StringIO()
        w = csv.writer(buf, delimiter=";")        # ";" abre certinho no Excel em PT-BR
        w.writerow(colunas)
        w.writerows(linhas)
        return Response("﻿" + buf.getvalue(), mimetype="text/csv",
                        headers={"Content-Disposition": f"attachment; filename={nome}.csv"})

    if formato == "xlsx":
        wb = Workbook()
        ws = wb.active
        ws.title = cfg["fonte"][:31]
        ws.append(colunas)
        for cel in ws[1]:
            cel.font = Font(bold=True, color="FFFFFF")
            cel.fill = PatternFill("solid", fgColor="1F4E78")
        for l in linhas:
            ws.append([float(v) if hasattr(v, "is_finite") else v for v in l])
        for col in ws.columns:
            largura = max(len(str(c.value or "")) for c in col[:200])
            ws.column_dimensions[col[0].column_letter].width = min(largura + 2, 50)
        ws.freeze_panes = "A2"
        buf = io.BytesIO()
        wb.save(buf)
        buf.seek(0)
        return send_file(buf, as_attachment=True, download_name=f"{nome}.xlsx",
                         mimetype="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    abort(404)


if __name__ == "__main__":
    app.run(debug=True, port=int(os.getenv("PORT", 5000)))
