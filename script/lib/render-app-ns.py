#!/usr/bin/env python3
"""アプリの Pipeline と Argo CD Application を、サイトの Namespace 向けに書き換える (stdin → stdout)。1 クラスタ構成用。

使い方: render-app-ns.py <Namespace>

アプリのリポジトリは直さない。deploy/base のイメージ名は quarkusdroneshop-demo のままなので、
kustomize の images の「元の名前」は、書き換えずに残す (残さないと、差し替えが効かない)。
"""
import re
import sys

BASE = "quarkusdroneshop-demo"
REGISTRY = "image-registry.openshift-image-registry.svc:5000"


def render(text: str, ns: str) -> str:
    if ns == BASE:
        return text
    docs = re.split(r"(?m)^---[ \t]*$", text)
    return "---".join(_render_doc(d, ns) for d in docs)


def _render_doc(doc: str, ns: str) -> str:
    out = re.sub(rf"{BASE}(?![-\w])", ns, doc)
    # Pipeline: candidate の kustomize (images の name は、deploy/base に書かれた元の名前)
    image = re.search(rf"REPO={re.escape(REGISTRY)}/\$NS/([\w-]+)", out)
    if image:
        out = re.sub(r"(?m)^(\s*- name: )\$REPO[ \t]*$", rf"\g<1>{REGISTRY}/{BASE}/{image[1]}", out)
    # Task argocd-release: Application の kustomize.images は「元の名前=新しいイメージ」
    out = out.replace(r'\"${REPO}=${IMAGE}\"', rf'\"{REGISTRY}/{BASE}/${{APP_NAME}}=${{IMAGE}}\"')
    # Application: 最初の Sync から、サイトの Namespace のイメージを使う
    if re.search(r"(?m)^kind: Application[ \t]*$", out):
        app = re.search(r"(?m)^  name: quarkusdroneshop-([\w-]+)[ \t]*$", out)
        if app:
            name = "homeoffice-backend" if app[1] in ("homeoffice", "homeofficebackend", "homeoffice-backend") else app[1]
            out = re.sub(
                r"(?m)^(    path: deploy/base[ \t]*\n)",
                rf"\g<1>    kustomize:\n      images:\n        - {REGISTRY}/{BASE}/{name}={REGISTRY}/{ns}/{name}:latest\n",
                out,
            )
    return out


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("使い方: render-app-ns.py <Namespace>")
    sys.stdout.write(render(sys.stdin.read(), sys.argv[1]))
