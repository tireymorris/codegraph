// Rewrites of source a grammar can't read, keeping every line and column in place.

const blank = (text) => text.replace(/[^\n]/g, " ");

// Keeps the first branch of `#if … #else … #endif` and blanks the directives, which can split a statement in two.
export function withoutConditionals(source) {
  const open = [];
  let continued = false;
  return source
    .split("\n")
    .map((line) => {
      const directive = !continued && line.match(/^\s*#\s*(if|ifdef|ifndef|elif|elseif|else|endif)\b/)?.[1];
      const wasContinued = continued;
      continued = line.endsWith("\\") && (Boolean(directive) || wasContinued);
      if (directive) {
        if (directive.startsWith("if")) open.push(false);
        else if (directive === "endif") open.pop();
        else if (open.length) open[open.length - 1] = true;
      }
      return directive || wasContinued || open.some(Boolean) ? blank(line) : line;
    })
    .join("\n");
}

// Blanks macros that stand where C and C++ allow nothing: alone on a line, after a parameter list, before a class name.
export function withoutMacros(source) {
  return withoutConditionals(source)
    .replace(/^[ \t]*[A-Z][A-Z0-9_]{3,}(?:\([^()\n;{}]*\))?[ \t]*$/gm, blank)
    .replace(/(?<=\)\s{0,12}(?:const\s{1,4})?(?:noexcept\s{1,4})?)\b[A-Z][A-Z0-9_]{3,}\((?:[^()]|\([^()]*\))*\)(?=\s{0,12}(?:[;{]|override\b|[A-Z][A-Z0-9_]{3,}\())/g, blank)
    .replace(/(?<=\b(?:const|noexcept)&?&?\s|\)\s)[A-Z][A-Z0-9_]{5,}(?=\s{0,12}[;{])/g, blank)
    .replace(/(?<=\b(?:class|struct)\s+)[A-Z][A-Z0-9_]{3,}(?:\([^()\n]*\))?(?=\s+\w)/g, blank)
    .replace(/(?<=^|\s)__attribute__\s*\(\((?:[^()]|\([^()]*\))*\)\)/gm, blank);
}

// The Swift grammar stumbles on `if let x = try? await` and predates `#expect(…)` macros and typed `if let order: Order = …`.
export function plainSwift(source) {
  return withoutConditionals(source)
    .replace(/\bawait\b/g, blank)
    .replace(/#(?=(?:expect|require|Preview|Predicate)\b)/g, " ")
    .replace(/(?<=\b(?:let|var)\s+\w+)\s*:\s*[\w.]+(?:<[^=\n]*>)?[?!]?(?=\s*=\s*try\b)/g, blank);
}
