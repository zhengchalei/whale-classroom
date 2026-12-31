// lesson.js constructs the numeric activities shared by the board and notebooks.
// Every built-in activity stores a topic and dimensions instead of saving a
// rendered diagram. Those parameters determine the displayed measurements,
// teaching prompts and numeric grading rule so a retry reproduces the same
// question even after a page reload.
//
// A photograph can contain a question outside this catalog. Its independent
// text, answer and explanation travel together and must pass a separate shape
// check before display. No model response supplies executable code, SVG markup
// or the grading formula for the built-in activities.

// topics lists the names displayed by the picker, notebook filters and board header.
export const topics = ['平行四边形的面积', '三角形的面积', '长方形的面积', '认识分数']
// initial selects a 3-4-5 triangle on the left of the opening parallelogram.
export const initial = {kind:0, b:8, h:4}

// generate builds a different example while keeping the requested topic.
// The fraction activity uses b for total slices and h for shaded slices.
// Geometry uses even heights to keep all triangle answers integral. A custom
// photo has no local generator, so callers request related examples from
// the model instead. Excluding the previous dimensions makes the next
// exercise visibly different even when the topic has not changed.
export function generate(kind, previous = {}) {
  let b, h
  do {
    // Keep bases wide enough for the three-quarter-height shear in the diagram.
    b = 6 + Math.floor(Math.random() * 7)
    h = kind === 3 ? 1 + Math.floor(Math.random() * (b - 1)) : 4 + 2 * Math.floor(Math.random() * 2)
  } while (previous.kind === kind && b === previous.b && h === previous.h)
  return {kind, b, h}
}

// validProblem reports whether a stored or generated exercise is safe to render.
// Only finite numeric answers can use the number entry control. The drawing
// code also needs positive dimensions and a nonempty unshaded portion.
export function validProblem(p) {
  if (!p || typeof p !== 'object') return false
  if (p.kind === 4) {
    // Limit model-generated text to the space available in a scrollable tablet question.
    return [p.title,p.prompt,p.hint,p.explain,p.unit].every((s,i) => typeof s === 'string' &&
      s.length <= [24,350,180,450,12][i] && (i === 4 || s.trim())) &&
      Number.isFinite(p.answer) && /^-?\d{1,10}(\.\d{1,5})?$/.test(String(p.answer))
  }
  return [0,1,2,3].includes(p.kind) && Number.isInteger(p.b) && p.b >= 6 && p.b <= 12 &&
    Number.isInteger(p.h) && (p.kind === 3 ? p.h > 0 && p.h < p.b : [4,6].includes(p.h))
}

// describe derives teaching text and grading values from a validated exercise.
// The board displays a short question alongside the drawing. Voice and text
// models receive the additional details string because they cannot inspect
// that drawing. Geometry uses the same ratio for the slanted side and the
// shear as the diagram, keeping its length consistent with the perpendicular
// height. Custom questions carry their own explanation through replays.
export function describe(p) {
  const {kind, b, h} = p
  if (kind === 4) return {...p, details:p.prompt, intro:p.hint}
  const title = topics[kind]
  if (kind === 3) return {
    title, prompt:'蓝色部分占整个圆的几分之几？请填写分子。',
    details:`圆被平均分成 ${b} 份，蓝色部分有 ${h} 份。`, unit:`/ ${b}`, answer:h,
    intro:'观察一下这个圆，你能数出涂成蓝色的有几份吗？',
    hint:'分母表示平均分了几份，分子表示取了其中的几份。数一数蓝色的小块吧！',
    explain:`一共有 ${b} 份，涂成蓝色的是 ${h} 份，所以分子是 ${h}。`
  }
  const shape = ['平行四边形','三角形','长方形'][kind]
  // The slanted side is the hypotenuse in a scaled 3-4-5 triangle.
  const side = h * 1.25
  const formula = ['底 × 高','底 × 高 ÷ 2','长 × 宽'][kind]
  const answer = b * h / (kind === 1 ? 2 : 1)
  return {
    title, side, prompt:`求下图中${shape}的面积。`, unit:'cm²', answer,
    details:`${shape}，${kind === 2 ? `长 ${b} cm，宽 ${h} cm` : `底 ${b} cm，高 ${h} cm，左斜边 ${side} cm`}。`,
    intro:`想一想，${shape}的面积公式是什么呢？`,
    hint:['找一找，哪条线与底边垂直？计算面积要用底和对应的高相乘。','两个完全一样的三角形，可以拼成一个平行四边形。一个三角形占它的几分之几？','每行可以排几个 1 平方厘米的小方格？一共可以排几行？'][kind],
    explain:`${shape}的面积 = ${formula} = ${b} × ${h}${kind === 1 ? ' ÷ 2' : ''} = ${answer} 平方厘米。`
  }
}

// check returns the immediate feedback for a numeric submission. The slanted
// side message asks the learner to verify a possible misconception; identical
// answers alone cannot establish which calculation a child actually attempted.
export function check(p, value) {
  const lesson = describe(p)
  if (value === lesson.answer) return {right:true, text:`答对啦！${lesson.explain}`}
  if (p.kind === 0 && value === p.b * lesson.side)
    return {right:false, text:`你是不是用了 ${p.b} × ${lesson.side}？斜边和高有什么不同？看看橙色的虚线。`}
  return {right:false, text:`再试一次吧！${lesson.hint}`}
}
