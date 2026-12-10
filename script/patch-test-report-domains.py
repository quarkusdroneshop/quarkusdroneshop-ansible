#!/usr/bin/env python3
"""test-report プラグインの scalprum バンドルに埋め込まれた a/b/c-cluster のドメイン表を、
secrets-rhdh.yaml の CLUSTER_DOMAIN_A/B/C で置き換える (クラスタを作り直しても旧ドメインのまま残らないように)。
  使い方: patch-test-report-domains.py <dist-scalprum/static> <secrets-rhdh.yaml>
"""
import glob, re, sys
static, secrets = sys.argv[1], sys.argv[2]
dom = dict(re.findall(r'(?m)^\s+CLUSTER_DOMAIN_([ABC]):\s*"([^"]+)"', open(secrets).read()))
if len(dom) != 3: sys.exit("CLUSTER_DOMAIN_A/B/C が secrets に見つかりません")
new = '{"a-cluster":"%s","b-cluster":"%s","c-cluster":"%s"}' % (dom["A"], dom["B"], dom["C"])
pat = re.compile(r'\{"a-cluster":"[^"]*","b-cluster":"[^"]*","c-cluster":"[^"]*"\}')
n = 0
for f in glob.glob(static + "/*.js"):
    s = open(f, encoding="utf-8").read()
    if pat.search(s):
        open(f, "w", encoding="utf-8").write(pat.sub(lambda m: new, s)); n += 1; print("patched", f)
print("files patched:", n)
