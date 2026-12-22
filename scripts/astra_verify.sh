#!/usr/bin/env bash
# Run in an isolated macOS 14+ checkout with the pinned SwiftPM dependency already present.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/home" "$tmp/tmp"
export HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home" TMPDIR="$tmp/tmp"
export SKYDRIVE_COMMANDS_DIR="$PWD/Commands" SKYDRIVE_SCENE_SYNTHETIC=1
unset SKYDRIVE_PHASE5_TEST_KEY SKYDRIVE_PHASE5_SECONDARY_TEST_KEY
git rev-parse HEAD
python3 scripts/astra_fixtures.py --held-out "$tmp/held.txt"
echo "Пропуск внешних моделей, микрофона и захвата экрана. Только синтетические данные."
if [[ "$(uname -s)" != Darwin ]]; then
    if command -v swiftc >/dev/null; then
        swiftc --version
        swiftc -frontend -parse -swift-version 6 Sources/SkyDriveCore/*/*.swift \
            Sources/SkyDriveBench/{AgentCheck,Phase5*}.swift Tests/SkyDriveCoreTests/Astra*.swift scripts/astra_speech_probe.swift
    else
        echo "Пропуск синтаксической проверки. Нужен swiftc 6."
    fi
    echo "Пропуск сборки, SwiftPM-тестов, AgentCheck и пакета. Нужен macOS SDK."
    echo "Ниже только проверка сохранённых результатов Linux."
    report=bench_results/astra/ru30-final-linux.tsv
    [[ -f "$report" ]] || report=bench_results/astra/ru30-linux.tsv
    python3 scripts/astra_metrics.py "$report"
    if [[ -f bench_results/astra/phase5_linux.tsv ]]; then
        python3 scripts/astra_fixtures.py --report bench_results/astra/phase5_linux.tsv
    fi
    exit 0
fi

swift --version
pin=$(python3 -c 'import json; print(next(p["state"]["revision"] for p in json.load(open("Package.resolved"))["pins"] if p["identity"]=="fluidaudio"))')
if [[ ! -e .build/checkouts/FluidAudio/.git ]] || [[ "$(git -C .build/checkouts/FluidAudio rev-parse HEAD)" != "$pin" ]]; then
    echo "Пропуск проверок macOS. В .build/checkouts нет закреплённой версии FluidAudio. Загрузок не будет." >&2
    exit 2
fi
offline=(--disable-automatic-resolution --skip-update)
suites='VoiceNoiseTests|VoiceUnderstandingTests|ClosedLoopAgentTests|RiskTableButtonTests|StopTests|SpeculationTests|Astra|ChaosTests|SceneRuntimeTests|EndpointPolicyTests|FirewallEngineTests'
suites+='|ReviewFixTests|ClickByNameRiskTests|ProviderWireReplayTests|ProviderCatalogTests|FallbackTests'
# Optional Foundation presentation tests from newer main. No window or microphone.
suites+='|UXRunTests|UXSoundTests|UXResultTests|UXCursorAimTests|UXIslandTests|UXSoundAssetTests'
if ! bash scripts/test.sh -j 2 "${offline[@]}" --filter "$suites" >"$tmp/tests.log" 2>&1; then
    grep -E 'error:|✘|failed' "$tmp/tests.log" | tail -20 | cut -c1-180 >&2 || true
    exit 1
fi
tail -1 "$tmp/tests.log"
python3 scripts/astra_metrics.py "$tmp/tests.log"

swift build -c release -j 2 --product SkyDriveBench "${offline[@]}"
bench=.build/release/SkyDriveBench
"$bench" agent-check
"$bench" agent-check --vision
"$bench" phase5 --offline --held-out "$tmp/held.txt" --out-dir "$tmp/phase" --label check
python3 scripts/astra_fixtures.py --report "$tmp/phase/phase5_check.tsv"
if [[ -n "${ASTRA_AUDIO_HOME:-}" ]]; then
    # Explicit fixture home populated beforehand, containing GigaAM and Silero.
    HOME="$ASTRA_AUDIO_HOME" CFFIXED_USER_HOME="$ASTRA_AUDIO_HOME" "$bench" agent-check --audio --rates --pauses --noise
else
    echo "Пропуск аудио AgentCheck. Нужен изолированный ASTRA_AUDIO_HOME с готовыми моделями."
fi
swift build -c release -j 2 --product SkyDriveApp "${offline[@]}"
if [[ -f Vendor/onnxruntime/libonnxruntime.dylib ]]; then
    SKYDRIVE_OUTPUT_DIR="$tmp/out" SKYDRIVE_SIGN_KEYCHAIN="$tmp/none" SKYDRIVE_SIGN_PASSWORD_FILE="$tmp/none-pw" \
        SKYDRIVE_ADHOC=1 SKYDRIVE_VERIFY_AGENT=1 SKYDRIVE_ZIP=0 JOBS=2 bash scripts/build_app.sh
else
    echo "Пропуск пакета и самопроверки. В Vendor нет ONNX Runtime."
fi
