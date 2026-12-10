# check_* 스크립트가 설정 파일을 source 하기 전에 사용할 경로를 선택한다.
config_path() {
    if [ -n "${ISEKAI_CONFIG_DIR:-}" ]; then
        printf '%s/%s\n' "$ISEKAI_CONFIG_DIR" "$1"
    elif [ -e "/etc/isekai-stalker/$1" ] || [ -L "/etc/isekai-stalker/$1" ]; then
        printf '/etc/isekai-stalker/%s\n' "$1"
    else
        printf '%s/%s\n' "$SCRIPT_DIR" "$1"
    fi
}
