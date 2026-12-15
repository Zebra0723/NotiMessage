// Text files bundled into the engine (import x from "./file.md" with { type: "text" }).
declare module "*.md" {
  const text: string;
  export default text;
}
