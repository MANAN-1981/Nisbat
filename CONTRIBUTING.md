# Contributing to Nisbat

Start with the [setup guide](docs/setup.md) and [architecture walkthrough](docs/architecture.md). The Flutter project lives under `nisbat/`. You can run the automated tests without access to the maintainer's Firebase project.

## Before opening a change

1. Check [existing issues](https://github.com/MANAN-1981/Nisbat/issues). Discuss changes to identity, storage, permissions or the wire format before starting a large implementation.
2. Fork the repository and create a focused branch. Keep generated Flutter build files and credentials out of the change.
3. Include a regression test for behavior changes. If a Dart model changes, regenerate its adapters from the Flutter directory with `dart run build_runner build` and inspect the diff.
4. Run Flutter analysis, Flutter tests, function tests and the Firestore emulator checks in [setup](docs/setup.md). Record what you tested and any missing device coverage in the pull request.
5. Keep docs aligned with behavior. For schema changes, describe the old and new representation, restart behavior, migration failures and recovery. For message changes, check duplicates, out-of-order arrival, reconnects and wrong-peer receipts.

## Safe collaboration

Use synthetic chat data, test projects and disposable identities. Redact logs and screenshots. Report sensitive issues through the [security policy](SECURITY.md). Treat contributors respectfully and focus reviews on reproducible behavior. By contributing, you agree to license your contributions under the [MIT License](LICENSE).
