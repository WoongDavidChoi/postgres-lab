"""raw/*.md(서버에서 실제로 실행한 입력과 출력)와 notes_ko/en.txt(설명)로 docs-ko/와 postgres_lab/(영어) 문서를 만든다.

notes 형식
  @@README            README 아래쪽에 붙는 본문 (핵심, 용어, 시작 전에)
  @@S3=slug|제목|목표  시나리오 3의 파일 이름, 제목, 목표. 본문은 '한눈에 보기'
  @@3-1=제목           단계 3-1의 설명. 제목을 비우면 raw의 한국어 제목을 쓴다
"""
import pathlib, re
R = pathlib.Path(__file__).resolve().parent.parent
RAW = ('raw_00_03.md', 'raw_04_05.md', 'raw_06_07.md', 'raw_08_09.md', 'raw_10_12.md')
raw = '\n'.join((R/'raw'/f).read_text() for f in RAW)
steps = {m[1]: (m[2], m[3], m[4].strip('\n')) for m in re.finditer(
    r'^### (\d+-\d+)\. ([^\n]*)\n\s*```bash\n(.*?)\n```\n\n```text\n(.*?)\n```\n\n\(exit code', raw, re.S | re.M)}
assert len(steps) == raw.count('\n### '), (len(steps), raw.count('\n### '))

L = {
 'ko': dict(dir='docs-ko', title='PostgreSQL 실습', intro='각 단계는 **입력**(명령어), **출력**(실제 결과), **설명**으로 되어 있습니다.',
            head='| # | 시나리오 | 목표 |', glance='한눈에 보기', i='입력', o='출력', e='설명', prev='이전', idx='목차', next='다음',
            none='(출력 없음)'),
 'en': dict(dir='postgres_lab', title='PostgreSQL Hands-on Lab', intro='Each step shows the **input** (command), the **output** (actual result), and an **explanation**.',
            head='| # | Scenario | Goal |', glance='At a glance', i='Input', o='Output', e='Explanation', prev='Previous', idx='Index', next='Next',
            none='(no output)'),
}

def key(k):
    a, b = k.split('-'); return int(a), int(b)

for lang, t in L.items():
    notes = {k: (h, b.strip()) for k, h, b in re.findall(
        r'^@@([^\s=]+)=?([^\n]*)\n(.*?)(?=^@@|\Z)', (R/f'scripts/notes_{lang}.txt').read_text(), re.S | re.M)}
    secs = [(k[1:], *v[0].split('|')) for k, v in notes.items() if re.fullmatch(r'S\d+', k)]
    step_notes = {k for k in notes if k[0].isdigit()}
    assert set(steps) == step_notes, sorted(set(steps) ^ step_notes, key=key)
    D = R/t['dir']; D.mkdir(exist_ok=True)
    files = {s: f'{int(s):02d}-{slug}.md' for s, slug, _, _ in secs}
    for n, (s, _, title, goal) in enumerate(secs):
        out = [f'# {s}. {title}', goal, f"## {t['glance']}", notes['S' + s][1]]
        for k in sorted((k for k in steps if k.split('-')[0] == s), key=key):
            ko_title, cmd, res = steps[k]
            if lang == 'en': cmd = cmd.replace('source /root/pg-handson/resume.sh', 'source resume.sh')
            out += [f"## {k}. {notes[k][0] or ko_title}", f"**{t['i']}**\n\n```bash\n{cmd}\n```",
                    f"**{t['o']}**\n\n```text\n{res or t['none']}\n```", f"**{t['e']}**", notes[k][1]]
        nav = [f"[{t['idx']}](README.md)"]
        if n: nav.insert(0, f"[{t['prev']}]({files[secs[n-1][0]]})")
        if n + 1 < len(secs): nav.append(f"[{t['next']}]({files[secs[n+1][0]]})")
        (D/files[s]).write_text('\n\n'.join(out + ['---', ' | '.join(nav)]) + '\n')
    rows = '\n'.join(f'| {s} | [{ti}]({files[s]}) | {g} |' for s, _, ti, g in secs)
    (D/'README.md').write_text(f"# {t['title']}\n\n{t['intro']}\n\n{t['head']}\n|---|---|---|\n{rows}\n\n{notes['README'][1]}\n")
    print(lang, len(secs), 'scenarios,', len(steps), 'steps')
