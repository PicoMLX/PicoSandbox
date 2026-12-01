#!/bin/sh
# Checks the tools disk from a fresh sandbox: each toolchain builds or renders something, with
# the environment commands get and /opt/tools read-only.
# Usage: scripts/tools-check.sh [account]   (deletes and recreates that account's sandbox)
set -eu
cd "$(dirname "$0")/.."
ACCOUNT="${1:-tools-check}"
BIN=.build/debug/sandbox-spike
"$BIN" reset --account "$ACCOUNT" >/dev/null 2>&1 || true
"$BIN" run --account "$ACCOUNT" --timeout 900 '
set -e
cd /root && mkdir -p check && cd check
step() { printf "\n== %s\n" "$*"; }

step "read-only"
touch /opt/tools/x 2>&1 || true

step "Go"
printf "package main\nimport \"fmt\"\nfunc main() { fmt.Println(\"hello from go\") }\n" > hello.go
go run hello.go

step "Rust"
cargo new -q --vcs none hello-rs && cd hello-rs && cargo run -q && cd ..

step "Java"
printf "class Hello { public static void main(String[] a) { System.out.println(\"hello from java\"); } }\n" > Hello.java
java Hello.java

step "pandoc"
printf "# Title\n\nSome *text*.\n" | pandoc -t html

step "LaTeX"
printf "\\\\documentclass{article}\\\\begin{document}\$e^{i\\\\pi}+1=0\$\\\\end{document}\n" > doc.tex
pdflatex -interaction=nonstopmode doc.tex >/dev/null && ls -l doc.pdf

step "Manim"
cat > scene.py <<EOF
from manim import *

class Demo(Scene):
    def construct(self):
        formula = MathTex(r"e^{i\pi} + 1 = 0")
        label = Text("Pico Sandbox").next_to(formula, DOWN)
        self.play(Write(formula), FadeIn(label))
        self.wait(0.5)
EOF
start=$(date +%s)
manim -ql --progress_bar none scene.py Demo 2>&1 | tail -3
echo "rendered in $(( $(date +%s) - start )) s"
find media -name "*.mp4" -exec ls -l {} \;
ffprobe -v error -show_entries stream=codec_name,width,height,nb_frames -of csv=p=0 $(find media -name "Demo.mp4")
'
