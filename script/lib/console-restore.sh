# Console の /data を、作り直した直後に一度だけバックアップから戻す (datamesh-console.sh deploy が使う)。
#   印 (PVC の annotation) は、PVC を新しく作ったときにだけ付ける。印の無い PVC (使い始めたもの) には、戻さない。
#   RESTORE_DATA=n で戻さない。BACKUP_DIR でバックアップのフォルダを指定できる。
CONSOLE_RESTORE_KEY="datamesh-console-restore"

console_restore_mark() { # ns pvc
    oc annotate pvc "$2" -n "$1" "$CONSOLE_RESTORE_KEY=pending" --overwrite >/dev/null
}

source "$(dirname "${BASH_SOURCE[0]}")/backup-dir.sh"

console_auto_restore() { # ns pvc
    local ns="$1" pvc="$2" script dir state
    state="$(oc get pvc "$pvc" -n "$ns" -o jsonpath="{.metadata.annotations.$CONSOLE_RESTORE_KEY}" 2>/dev/null || true)"
    [ "$state" = pending ] || return 0
    if [ "${RESTORE_DATA:-y}" = n ]; then
        echo "RESTORE_DATA=n のため、Console のデータは戻しません"
        return 0
    fi
    script="${RESTORE_SCRIPT:-$SCRIPT_DIR/restore-from-backup.sh}"
    dir="${BACKUP_DIR:-$(latest_backup_dir "$SCRIPT_DIR/../../backup-dh-export")}"
    if [ ! -r "$dir/console/data.tar.gz" ]; then
        echo "Console のバックアップがないため、空のまま使います ($dir/console/data.tar.gz)"
        return 0
    fi
    echo "Console のデータをバックアップから戻します"
    if KUBECONFIG_DH="${KUBECONFIG:-$HOME/.kube/config}" \
            "$script" --apply --yes --only console --sites "" --backup "$dir" \
            && oc rollout status deployment/datamesh-console -n "$ns" --timeout=180s; then
        oc annotate pvc "$pvc" -n "$ns" "$CONSOLE_RESTORE_KEY=done" --overwrite >/dev/null
    else
        echo "警告: Console のデータを戻せませんでした。配備は完了しています。deploy をもう一度実行すると、やり直します" >&2
    fi
}
