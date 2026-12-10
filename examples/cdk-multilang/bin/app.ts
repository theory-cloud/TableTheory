import { App, Stage } from 'aws-cdk-lib';

import { MultilangDemoStack } from '../lib/multilang-demo-stack';

// CDK_SYNTH_NO_BUNDLING is set by the examples harness when it asserts the
// synthesized stack shape. Bundling the Go/Node/Python assets is irrelevant to
// that shape and needs toolchains and network the assertion must not depend on;
// a real deploy leaves it unset and bundles normally.
const context =
  process.env.CDK_SYNTH_NO_BUNDLING === '1'
    ? { 'aws:cdk:bundling-stacks': [] }
    : {};

const app = new App({ context });

// The demo is synthesized twice on purpose: once directly on the app and once
// inside a Stage. A Stage makes CDK emit a nested cloud assembly
// (cdk.out/assembly-<id>/...), which is the shape the post-synth runtime gate has
// to discover. With only the direct stack, `cdk synth` produces a flat cdk.out and
// the gate's nested-assembly traversal is never exercised by the real example.
new MultilangDemoStack(app, 'TheorydbMultilangDemoStack');

const stagedDemo = new Stage(app, 'ProdStage');
new MultilangDemoStack(stagedDemo, 'TheorydbMultilangDemoStack');
