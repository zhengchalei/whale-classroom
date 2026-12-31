import test from 'node:test'
import assert from 'node:assert/strict'
import {check,describe,generate,initial,validProblem} from '../src/lesson.js'

// lesson.test.mjs checks stable question generation, safe model-question shape
// and numeric grading without a browser. These cases keep the dimensions used
// to render SVG synchronized with the answer formulas and teaching feedback.

// Test catalog questions keep each built-in answer equal to its displayed dimensions.
// Repeated generation checks that allowed dimensions stay inside the same rendering rules.
test('catalog questions keep the displayed geometry and answer in agreement',()=>{
  // Exercise each generator enough times to cover both permitted height choices.
  for(let kind=0;kind<4;kind++) for(let run=0;run<30;run++) {
    const problem=generate(kind,initial)
    const info=describe(problem)
    assert.equal(validProblem(problem),true)
    assert.equal(check(problem,Number(info.answer)).right,true)
    assert.ok(info.details.length>8)
  }
})

// Test diagnostic distinguishes use of a slanted side from an ordinary wrong answer.
// The correct formula still succeeds after the misconception-specific feedback path.
test('a parallelogram slanted-side answer receives the matching misconception prompt',()=>{
  // This exact 3-4-5 slope makes the mistaken multiplication unambiguous.
  const result=check({kind:0,b:8,h:4},40)
  assert.equal(result.right,false)
  assert.match(result.text,/斜边和高/)
  assert.equal(check({kind:0,b:8,h:4},32).right,true)
})

// Test generated question validation rejects model strings and malformed dimensions before grading.
// These checks protect the dynamic activity boundary without requiring any service credentials.
test('model-created questions require bounded prompt text and numeric answers',()=>{
  // A custom question keeps its explanatory data but must still provide one numeric answer.
  const problem={kind:4,title:'分一分',prompt:'有 6 个橘子，平均分给 2 个小朋友，每人几个？',unit:'个',answer:3,hint:'一共几个？',explain:'6 ÷ 2 = 3。'}
  assert.equal(validProblem(problem),true)
  assert.equal(describe(problem).answer,3)
  assert.equal(validProblem({...problem,answer:'3'}),false)
  assert.equal(validProblem({...problem,prompt:' '.repeat(351)}),false)
  assert.equal(validProblem({kind:1,b:8,h:5}),false)
})
