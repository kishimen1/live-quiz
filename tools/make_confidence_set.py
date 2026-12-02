#!/usr/bin/env python3
"""確信度クイズの問題を、リアルタイム回答ツール用の問題セット（JSON）にする。

問題の原本は plans/AI活用ハンズオン_問題設計案.md（層A）で、読み取りには
11月19日版の 20261119/build_quiz.py の parse() をそのまま使う（原本・旧版は変更しない）。
癖の型の説明は 20261119/quiz_template.html の HABITS から読み取る。

問題を直すときは、設計案の Markdown を直してから、次のコマンドで作り直す。
    python3 20261130/live-quiz/tools/make_confidence_set.py
"""
import importlib.util
import json
import re
from pathlib import Path

HERE = Path(__file__).resolve().parent
TOOL = HERE.parent
WORKSPACE = TOOL.parent.parent
QUIZ_DIR = WORKSPACE / "20261119"
OUT = TOOL / "sets" / "01_confidence_quiz.json"


def load_build_quiz():
    spec = importlib.util.spec_from_file_location("build_quiz", QUIZ_DIR / "build_quiz.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def read_habits():
    text = (QUIZ_DIR / "quiz_template.html").read_text(encoding="utf-8")
    block = text.split("const HABITS = {", 1)[1].split("};", 1)[0]
    return dict(re.findall(r'"([^"]+型)":\s*"([^"]+)"', block))


def main():
    data = load_build_quiz().parse()
    questions = []
    for q in data["questions"]:
        item = {
            "id": q["id"], "kind": q["kind"], "title": q["title"],
            "situation": q["situation"], "question": q["question"], "explanation": q["explanation"],
            "options": [{"key": o["key"], "text": o["text"], **({"correct": True} if o["correct"] else {}),
                         **({"habit": o["habit"]} if o["habit"] else {})} for o in q["options"]],
        }
        if q["kind"] == "order":
            item["answer"] = q["answer"]
            item["altAnswer"] = q["altAnswer"]
            item["answerNote"] = q["answerNote"]
        questions.append(item)

    checklist = data["checklist"]
    reflection = data["reflection"]
    questions.append({"id": "summary", "kind": "summary", "label": "まとめ"})
    questions.append({
        "id": "R1", "kind": "poll-multi", "label": "振り返り1", "title": "振り返り（提出前の5つの問い）",
        "question": reflection[0],
        "options": [{"key": chr(65 + i), "text": c} for i, c in enumerate(checklist)]
                   + [{"key": chr(65 + len(checklist)), "text": "どれも当てはまらない（すべてできていた）"}],
        "explanation": "回答は人数だけを表示します。多かった問いを、職場で最初に試すことの候補にしてください。",
    })
    questions.append({
        "id": "R2", "kind": "text", "label": "振り返り2", "title": "振り返り（次に確認すること）",
        "question": reflection[1], "maxLength": 140,
    })

    out = {
        "title": "AI活用 確信度クイズ",
        "subtitle": f"大学業務の場面を題材にした{len(data['questions'])}問。答えと一緒に、その答えへの自信も選びます。",
        "intro": "正解数よりも、**「確実」と答えたのに外した問い**に注目します。",
        "confidence": True,
        "source": "plans/AI活用ハンズオン_問題設計案.md（層A・まとめ・振り返り）から tools/make_confidence_set.py で生成。"
                  "振り返り1は選択式に、振り返り2は匿名の自由記述にしている。",
        "habits": read_habits(),
        "checklist": checklist,
        "questions": questions,
    }
    for q in out["questions"]:
        if q["kind"] in ("single", "multi"):
            assert any(o.get("correct") for o in q["options"]), q["id"]
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(json.dumps(out, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(f"{len(data['questions'])}問＋まとめ＋振り返り2件を書き出しました: {OUT}")


if __name__ == "__main__":
    main()
