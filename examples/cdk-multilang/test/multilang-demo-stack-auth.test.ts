import assert from "node:assert/strict";
import test from "node:test";

import { App } from "aws-cdk-lib";
import { Template } from "aws-cdk-lib/assertions";

import { MultilangDemoStack } from "../lib/multilang-demo-stack";

// Scan row 03: the deployable demo originally published its Go, Node and Python
// function URLs with `AuthType: NONE`, so an unauthenticated caller could read and
// write through every runtime — and the handler's encrypt/decrypt path with them.
// The URLs now require IAM. Nothing pinned that, so a revert to `NONE`, or a new
// unauthenticated function URL, would ship silently: this asserts the synthesized
// template, which is the artifact that gets deployed.
test("repro_row03_function_urls_require_iam_and_grant_nothing_anonymous", () => {
  const app = new App();
  const stack = new MultilangDemoStack(app, "DemoStack");
  const template = Template.fromStack(stack);

  const urls = template.findResources("AWS::Lambda::Url");
  assert.ok(Object.keys(urls).length > 0, "the demo must declare function URLs");
  for (const [logicalId, resource] of Object.entries(urls)) {
    assert.equal(
      (resource as { Properties?: { AuthType?: string } }).Properties?.AuthType,
      "AWS_IAM",
      `${logicalId} must require IAM authentication`,
    );
  }

  // A permission that lets anyone invoke would defeat the URL auth type.
  const permissions = template.findResources("AWS::Lambda::Permission");
  for (const [logicalId, resource] of Object.entries(permissions)) {
    const principal = (resource as { Properties?: { Principal?: unknown } })
      .Properties?.Principal;
    assert.notEqual(
      principal,
      "*",
      `${logicalId} must not grant anonymous invoke permission`,
    );
  }
});
