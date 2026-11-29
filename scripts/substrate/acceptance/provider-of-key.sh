provider_var_of_key() {
  case "${1:-}" in
    sk-ant-*) echo ANTHROPIC_API_KEY ;;
    sk-or-*)  echo OPENROUTER_API_KEY ;;
    gsk_*)    echo GROQ_API_KEY ;;
    AIza*)    echo GOOGLE_API_KEY ;;
    cpk_*)    echo CHUTES_API_KEY ;;
    rpa_*)    echo RUNPOD_API_KEY ;;
    sk-*)     echo OPENAI_API_KEY ;;
    *)        echo "" ;;
  esac
}
resolve_provider_var() {
  local key="${1:-}" explicit="${2:-}" inferred
  inferred="$(provider_var_of_key "$key")"
  if [ -n "$explicit" ]; then
    if [ -n "$inferred" ] && [ "$inferred" != "$explicit" ]; then echo "provider-of-key: ACCEPTANCE_PROVIDER_VAR=$explicit, but the key's prefix says $inferred; using $explicit as set" >&2; fi
    echo "$explicit"
  elif [ -n "$inferred" ]; then
    echo "$inferred"
  else
    [ -n "$key" ] && echo "provider-of-key: the key's prefix names no provider; exporting it as ANTHROPIC_API_KEY (set ACCEPTANCE_PROVIDER_VAR to override)" >&2
    echo ANTHROPIC_API_KEY
  fi
}
