#!/usr/bin/env node
// Purpose: after `cdk synth`, assert locally that every synthesized Lambda
// function resolves to a supported runtime - across the whole cloud assembly,
// not just the templates that happen to sit at the top of cdk.out.
//
// This reads the synthesized output only: it never deploys, calls AWS, or
// mutates a stack.
//
// Discovery is the security-relevant part (THE-3780 row 45). A non-recursive
// readdirSync over `cdk.out` sees the top-level templates and misses every
// nested cloud assembly - the shape a CDK `Stage` produces - so an app that adds
// one keeps a green gate over arbitrary deprecated runtimes. The gate therefore:
//
//   * walks manifest.json, recursing into every `cdk:cloud-assembly` artifact;
//   * also walks the tree, so an assembly directory no manifest declares is a
//     finding rather than an accident;
//   * requires the manifest and the tree to agree in both directions: a declared
//     template that is absent, and a template nothing declares, both fail;
//   * counts `AWS::CloudFormation::Stack` resources against the nested templates
//     it actually found, so a nested stack cannot be silently unread;
//   * requires the assembly to contain at least one stack, and at least one
//     Lambda function runtime somewhere in it.
//
// The verdict sets are the runtime-deprecation gate's own, so a runtime admitted
// there is judged here exactly the same way. A function whose effective runtime
// is dynamic (a Ref object, an interpolation, or a non-string) fails closed: a
// synthesized template should already have resolved it.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  DEPRECATED_LAMBDA_RUNTIMES,
  SUPPORTED_LAMBDA_RUNTIMES,
} from "./check-lambda-runtime-deprecations.mjs";

class CheckFailure extends Error {}

function fail(message) {
  throw new CheckFailure(message);
}

function isObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function readJson(absolute, label) {
  try {
    return JSON.parse(fs.readFileSync(absolute, "utf8"));
  } catch (err) {
    fail(`${label} is not valid JSON: ${err.message}`);
  }
}

// Walk one assembly directory: its own manifest, its own templates, and every
// nested assembly beneath it. Anything ambiguous is recorded as a problem.
function scanAssembly(directory, state, label) {
  if (!fs.existsSync(directory) || !fs.statSync(directory).isDirectory()) {
    state.problems.push(`missing assembly directory ${directory}`);
    return;
  }
  state.assemblies += 1;

  const entries = fs.readdirSync(directory, { withFileTypes: true });
  const directTemplates = entries
    .filter((entry) => entry.isFile() && entry.name.endsWith(".template.json"))
    .map((entry) => entry.name)
    .sort();
  const subdirectories = entries.filter((entry) => entry.isDirectory()).map((entry) => entry.name).sort();

  const manifestPath = path.join(directory, "manifest.json");
  let declaredTemplates = [];
  let declaredAssemblies = [];
  let stacks = 0;
  if (fs.existsSync(manifestPath)) {
    const manifest = readJson(manifestPath, `${label}/manifest.json`);
    const artifacts = isObject(manifest.artifacts) ? manifest.artifacts : {};
    for (const artifact of Object.values(artifacts)) {
      if (!isObject(artifact)) continue;
      const properties = isObject(artifact.properties) ? artifact.properties : {};
      if (artifact.type === "aws:cloudformation:stack") {
        stacks += 1;
        if (typeof properties.templateFile === "string" && properties.templateFile) {
          declaredTemplates.push(path.basename(properties.templateFile));
        } else {
          state.problems.push(`${label}: stack artifact declares no templateFile`);
        }
      }
      if (artifact.type === "cdk:cloud-assembly") {
        if (typeof properties.directoryName === "string" && properties.directoryName) {
          declaredAssemblies.push(properties.directoryName);
        } else {
          state.problems.push(`${label}: cloud-assembly artifact declares no directoryName`);
        }
      }
    }
  } else {
    state.problems.push(`${label}: no manifest.json, so the assembly cannot be indexed`);
  }

  declaredTemplates = declaredTemplates.map((name) => path.basename(name)).sort();
  for (const name of declaredTemplates) {
    if (!directTemplates.includes(name)) {
      state.problems.push(`${label}: manifest declares ${name}, which is not in the assembly`);
    }
  }
  for (const name of directTemplates) {
    if (!declaredTemplates.includes(name)) {
      state.problems.push(`${label}: ${name} is not declared by the assembly manifest`);
    }
    state.templates.push({ absolute: path.join(directory, name), label: `${label}/${name}` });
    if (name.endsWith(".nested.template.json")) state.nestedTemplates.push(name);
  }
  state.stacks += stacks;

  for (const name of subdirectories) {
    const nested = path.join(directory, name);
    if (declaredAssemblies.includes(name) || fs.existsSync(path.join(nested, "manifest.json"))) {
      if (!declaredAssemblies.includes(name)) {
        state.problems.push(`${label}: ${name} is an assembly no manifest declares`);
      }
      scanAssembly(nested, state, `${label}/${name}`);
      continue;
    }
    if (containsTemplate(nested)) {
      state.problems.push(`${label}: ${name} holds templates but is not a declared assembly`);
    }
  }
}

function containsTemplate(directory) {
  for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
    if (entry.isFile() && entry.name.endsWith(".template.json")) return true;
    if (entry.isDirectory() && containsTemplate(path.join(directory, entry.name))) return true;
  }
  return false;
}

function discover(directory) {
  const state = {
    assemblies: 0,
    stacks: 0,
    templates: [],
    nestedTemplates: [],
    problems: [],
  };
  scanAssembly(directory, state, path.basename(directory));
  if (state.templates.length === 0) {
    fail(`no *.template.json under ${directory}`);
  }
  if (state.stacks === 0) {
    fail(`no AWS::CloudFormation::Stack artifact under ${directory} (${state.assemblies} assembly(ies))`);
  }
  return state;
}

function evaluateTemplates(directory) {
  if (!fs.existsSync(directory) || !fs.statSync(directory).isDirectory()) {
    fail(`missing synthesized output directory ${directory}`);
  }
  const assembly = discover(directory);
  const violations = [...assembly.problems];
  let functions = 0;
  let nestedStackResources = 0;

  for (const template of assembly.templates) {
    const file = template.label;
    const document = readJson(template.absolute, file);
    if (!isObject(document)) fail(`${file} is not a template object`);

    const resources = document.Resources;
    if (resources === undefined) continue;
    if (!isObject(resources)) fail(`${file} Resources is not an object`);

    const globalsRuntime = isObject(document.Globals) && isObject(document.Globals.Function)
      ? document.Globals.Function.Runtime
      : undefined;

    for (const [name, resource] of Object.entries(resources)) {
      if (!isObject(resource)) continue;
      if (resource.Type === "AWS::CloudFormation::Stack") {
        nestedStackResources += 1;
      }
      if (resource.Type !== "AWS::Lambda::Function" && resource.Type !== "AWS::Serverless::Function") {
        continue;
      }

      const properties = isObject(resource.Properties) ? resource.Properties : {};
      const explicitRuntime = properties.Runtime;
      if (explicitRuntime === undefined && properties.PackageType === "Image") continue;

      const effectiveRuntime = explicitRuntime === undefined ? globalsRuntime : explicitRuntime;
      if (
        typeof effectiveRuntime !== "string" ||
        effectiveRuntime.trim() === "" ||
        effectiveRuntime.includes("${")
      ) {
        violations.push(`${file}:${name} effective runtime is not a readable string`);
        continue;
      }

      functions += 1;
      if (DEPRECATED_LAMBDA_RUNTIMES.includes(effectiveRuntime)) {
        violations.push(`${file}:${name} declares '${effectiveRuntime}', which AWS has deprecated`);
      } else if (!SUPPORTED_LAMBDA_RUNTIMES.includes(effectiveRuntime)) {
        violations.push(
          `${file}:${name} declares '${effectiveRuntime}', which is neither a deprecated runtime ` +
            "nor a supported pinned runtime",
        );
      }
    }
  }

  // A nested stack whose template was never read is exactly the silent skip this
  // gate exists to prevent, so the counts must agree.
  if (nestedStackResources > assembly.nestedTemplates.length) {
    violations.push(
      `${nestedStackResources} AWS::CloudFormation::Stack resource(s) but only ` +
        `${assembly.nestedTemplates.length} nested template(s) in the assembly`,
    );
  }

  if (functions === 0) {
    fail(`no Lambda function runtime found across ${assembly.templates.length} synthesized template(s)`);
  }

  return {
    files: assembly.templates.length,
    assemblies: assembly.assemblies,
    stacks: assembly.stacks,
    functions,
    violations,
  };
}

function writeTemplate(root, name, value) {
  fs.mkdirSync(root, { recursive: true });
  fs.writeFileSync(path.join(root, name), JSON.stringify(value));
}

function writeManifest(root, artifacts) {
  fs.mkdirSync(root, { recursive: true });
  fs.writeFileSync(path.join(root, "manifest.json"), JSON.stringify({ version: "36.0.0", artifacts }));
}

function stackArtifact(templateFile) {
  return { type: "aws:cloudformation:stack", properties: { templateFile } };
}

function assemblyArtifact(directoryName) {
  return { type: "cdk:cloud-assembly", properties: { directoryName } };
}

function lambda(runtime) {
  return { Type: "AWS::Lambda::Function", Properties: { Runtime: runtime } };
}

function expectFailure(label, directory, expected) {
  try {
    evaluateTemplates(directory);
  } catch (err) {
    if (!(err instanceof CheckFailure) || !err.message.includes(expected)) {
      throw new CheckFailure(
        `self-test ${label}: expected failure containing ${JSON.stringify(expected)}, got ` +
          `${err.name}: ${err.message}`,
      );
    }
    return;
  }
  throw new CheckFailure(`self-test ${label}: expected a failure, but the assertion passed`);
}

function expectViolation(label, directory, expected) {
  const result = evaluateTemplates(directory);
  if (!result.violations.some((entry) => entry.includes(expected))) {
    throw new CheckFailure(
      `self-test ${label}: expected a violation containing ${JSON.stringify(expected)}, got ` +
        JSON.stringify(result.violations),
    );
  }
  return result;
}

function runSelfTest() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "tabletheory-cdk-synth-runtimes-"));
  const controls = [];
  try {
    // 1. A supported top-level stack.
    const supported = path.join(root, "supported");
    writeTemplate(supported, "stack.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeManifest(supported, { stack: stackArtifact("stack.template.json") });
    const supportedResult = evaluateTemplates(supported);
    if (supportedResult.violations.length > 0 || supportedResult.functions !== 1) {
      throw new CheckFailure("self-test supported template was not accepted");
    }
    controls.push("supported template");

    // 2. A deprecated per-resource runtime overriding a supported Globals value.
    const override = path.join(root, "override");
    writeTemplate(override, "stack.template.json", {
      Globals: { Function: { Runtime: "provided.al2023" } },
      Resources: { Fn: lambda("provided.al2") },
    });
    writeManifest(override, { stack: stackArtifact("stack.template.json") });
    expectViolation("deprecated override", override, "AWS has deprecated");
    controls.push("deprecated override");

    // 3. A dynamic runtime that synthesis should already have resolved.
    const dynamic = path.join(root, "dynamic");
    writeTemplate(dynamic, "stack.template.json", {
      Globals: { Function: { Runtime: "provided.al2023" } },
      Resources: {
        Good: lambda("provided.al2023"),
        Fn: { Type: "AWS::Lambda::Function", Properties: { Runtime: { Ref: "RuntimeParameter" } } },
      },
    });
    writeManifest(dynamic, { stack: stackArtifact("stack.template.json") });
    expectViolation("dynamic override", dynamic, "not a readable string");
    controls.push("dynamic override");

    // 4. A template with no functions at all.
    const empty = path.join(root, "empty");
    writeTemplate(empty, "stack.template.json", { Resources: {} });
    writeManifest(empty, { stack: stackArtifact("stack.template.json") });
    expectFailure("empty template", empty, "no Lambda function runtime");
    controls.push("empty template");

    // 5. THE ROW: a nested cloud assembly (a CDK Stage) carrying a deprecated
    //    runtime, while the top-level stack stays clean. A non-recursive read of
    //    cdk.out reports PASS here.
    const staged = path.join(root, "staged");
    writeTemplate(staged, "App.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeTemplate(
      path.join(staged, "assembly-Prod"),
      "App.template.json",
      { Resources: { Fn: lambda("nodejs8.10") } },
    );
    writeManifest(staged, {
      app: stackArtifact("App.template.json"),
      "assembly-Prod": assemblyArtifact("assembly-Prod"),
    });
    writeManifest(path.join(staged, "assembly-Prod"), { app: stackArtifact("App.template.json") });
    const stagedResult = expectViolation("nested cloud assembly", staged, "AWS has deprecated");
    if (stagedResult.assemblies !== 2 || stagedResult.files !== 2) {
      throw new CheckFailure(
        `self-test nested cloud assembly: expected 2 assemblies and 2 templates, got ` +
          `${stagedResult.assemblies}/${stagedResult.files}`,
      );
    }
    controls.push("nested cloud assembly");

    // 6. A nested stack whose template sits beside its parent.
    const nestedStack = path.join(root, "nested-stack");
    writeTemplate(nestedStack, "App.template.json", {
      Resources: {
        Fn: lambda("provided.al2023"),
        Nested: { Type: "AWS::CloudFormation::Stack", Properties: { TemplateURL: "x" } },
      },
    });
    writeTemplate(nestedStack, "AppNested.nested.template.json", { Resources: { Nested: lambda("nodejs8.10") } });
    writeManifest(nestedStack, {
      app: stackArtifact("App.template.json"),
      nested: stackArtifact("AppNested.nested.template.json"),
    });
    expectViolation("nested stack template", nestedStack, "AWS has deprecated");
    controls.push("nested stack template");

    // 7. A nested stack resource with no nested template: the count must not agree.
    const orphanNested = path.join(root, "orphan-nested");
    writeTemplate(orphanNested, "App.template.json", {
      Resources: {
        Fn: lambda("provided.al2023"),
        Nested: { Type: "AWS::CloudFormation::Stack", Properties: { TemplateURL: "x" } },
      },
    });
    writeManifest(orphanNested, { app: stackArtifact("App.template.json") });
    expectViolation("missing nested template", orphanNested, "nested template(s) in the assembly");
    controls.push("missing nested template");

    // 8. A template the manifest does not declare.
    const orphan = path.join(root, "orphan-template");
    writeTemplate(orphan, "App.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeTemplate(orphan, "Stray.template.json", { Resources: { Fn: lambda("nodejs8.10") } });
    writeManifest(orphan, { app: stackArtifact("App.template.json") });
    expectViolation("undeclared template", orphan, "is not declared by the assembly manifest");
    controls.push("undeclared template");

    // 9. A manifest entry whose file is absent.
    const absent = path.join(root, "absent-template");
    writeTemplate(absent, "App.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeManifest(absent, {
      app: stackArtifact("App.template.json"),
      ghost: stackArtifact("Ghost.template.json"),
    });
    expectViolation("absent declared template", absent, "manifest declares Ghost.template.json");
    controls.push("absent declared template");

    // 10. An assembly directory no manifest declares.
    const undeclared = path.join(root, "undeclared-assembly");
    writeTemplate(undeclared, "App.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeTemplate(
      path.join(undeclared, "assembly-Dev"),
      "App.template.json",
      { Resources: { Fn: lambda("nodejs8.10") } },
    );
    writeManifest(undeclared, { app: stackArtifact("App.template.json") });
    writeManifest(path.join(undeclared, "assembly-Dev"), { app: stackArtifact("App.template.json") });
    expectViolation("undeclared assembly", undeclared, "is an assembly no manifest declares");
    controls.push("undeclared assembly");

    // 11. Several stacks in one assembly are all read.
    const multi = path.join(root, "multi-stack");
    writeTemplate(multi, "A.template.json", { Resources: { Fn: lambda("provided.al2023") } });
    writeTemplate(multi, "B.template.json", { Resources: { Fn: lambda("nodejs8.10") } });
    writeManifest(multi, {
      a: stackArtifact("A.template.json"),
      b: stackArtifact("B.template.json"),
    });
    const multiResult = expectViolation("multiple stacks", multi, "B.template.json");
    if (multiResult.stacks !== 2) {
      throw new CheckFailure(`self-test multiple stacks: expected 2 stacks, got ${multiResult.stacks}`);
    }
    controls.push("multiple stacks");

    console.log(`cdk-synth-runtimes self-test: PASS (${controls.join(", ")})`);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.length === 1 && args[0] === "--self-test") {
    runSelfTest();
    return;
  }
  if (args.length !== 1) {
    fail("usage: node scripts/verify-cdk-synth-runtimes.mjs <cdk.out-dir> | --self-test");
  }

  const result = evaluateTemplates(args[0]);
  if (result.violations.length > 0) {
    for (const violation of result.violations) {
      console.error(`cdk-synth-runtimes: ${violation}`);
    }
    fail(
      `${result.violations.length} synthesized Lambda runtime declaration(s) are deprecated or ` +
        `unmodelled (${result.functions} functions across ${result.files} template(s) in ` +
        `${result.assemblies} assembly(ies))`,
    );
  }
  console.log(
    `cdk-synth-runtimes: PASS (${result.functions} Lambda function(s) across ` +
      `${result.files} synthesized template(s) in ${result.assemblies} assembly(ies); ` +
      "all effective runtimes supported)",
  );
}

const invokedDirectly =
  process.argv[1] !== undefined && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (invokedDirectly) {
  try {
    main();
  } catch (err) {
    if (err instanceof CheckFailure) {
      console.error(`cdk-synth-runtimes: FAIL (${err.message})`);
      process.exit(1);
    }
    throw err;
  }
}

export { evaluateTemplates, discover };
