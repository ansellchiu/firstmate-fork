const fs = require("fs");
const [skill, dest] = process.argv.slice(2);
const contract = fs.readFileSync(skill, "utf8")
  .split("Use this current renderer contract's labelled parts:\n")[1]
  ?.split("\n\n")[0];
if (!contract) throw new Error("Missing owned detail-label contract");
const labels = [...contract.matchAll(/`([^`]+:)`/g)].map((m) => m[1]);
if (!labels.length) throw new Error("Empty owned detail-label contract");
const cases = [];
for (const [i, documented] of labels.entries()) {
  const label = documented.replace("<x>", "B").replace("<y>", "A");
  for (const [j, detail] of [
    `${label} sentinel-${i}-0`,
    `${label}\nsentinel-${i}-1`,
    `${label}\n\nsentinel-${i}-2`,
    `  - ${label.toLowerCase()} sentinel-${i}-3`,
    `  * ${label} sentinel-${i}-4`,
    `  • ${label} sentinel-${i}-5`,
    `  1. ${label.slice(0, -1)}\nsentinel-${i}-6`,
  ].entries()) cases.push({detail, sentinel: `sentinel-${i}-${j}`, recognized: true});
}
for (const label of ["Done:", "Otherwise:", "Why now:", "Why it matters:",
  "Do nothing:", "No decision:", "What happened:", "Recommendation:",
  "Why this matters soon:", "Findings:", "We discussed Why this matters now:",
  "Why B beats A:", "Why B instead of A:", "Why this matters now today:"]) {
  cases.push({detail: `${label} ordinary prose`, recognized: false});
}
cases.push({detail: "Why this matters now:\n\nFound:\nEvidence: checked\n\nOption A:\n\nOption B:\nbody\n\nsecond paragraph\n\nRecommend:",
  boundary: true});
for (const detail of [
  "Option A is cheaper but riskier.",
  "Option A is cheaper.\nOption B is slower.",
  "Why B is better over A in every case",
  "Some context first.\n\nOption A:",
]) cases.push({detail, prose: detail.split(/\n+/)});
fs.writeFileSync(dest, JSON.stringify(cases));
process.stdout.write(JSON.stringify(cases.map((c, i) => ({
  key: `contract-${i}`, type: "decision", repo: "sample", title: `Contract ${i}`, detail: c.detail,
  options: [{value: "ok", label: "Proceed"}]
}))));
