import mermaid from "mermaid";

const darkMode = window.matchMedia("(prefers-color-scheme: dark)").matches;
mermaid.initialize({
  startOnLoad: false,
  securityLevel: "strict",
  suppressErrorRendering: true,
  maxTextSize: 16_384,
  maxEdges: 100,
  htmlLabels: false,
  theme: "base",
  darkMode,
  themeVariables: {
    darkMode,
    background: darkMode ? "#0d1822" : "#f5fbfc",
    primaryColor: darkMode ? "#162733" : "#e3f1f6",
    primaryTextColor: darkMode ? "#eef7fa" : "#0d293a",
    primaryBorderColor: darkMode ? "#98b7be" : "#55727e",
    lineColor: darkMode ? "#98b7be" : "#55727e",
    fontFamily: "-apple-system, sans-serif"
  }
});

window.renderDiagram = async source => {
  if (source.length > 16_384 || /^\s*---/.test(source) || source.includes("%%{")) return 0;
  const container = document.getElementById("diagram");
  try {
    const { svg } = await mermaid.render("riptide-diagram", source);
    container.innerHTML = svg;
    return Math.ceil(container.getBoundingClientRect().height);
  } catch {
    return 0;
  }
};
