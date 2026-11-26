# yaml-test-suite data-2022-01-17

The official YAML test suite, release `data-2022-01-17`
(https://github.com/yaml/yaml-test-suite), as its data branch lays it
out: one directory per case, several numbered ones below a case with
more than one. Only the files the reader's test needs are copied,
unchanged: `===` (the case's name), `in.yaml`, `in.json` (the values,
where JSON can say them) and `error` (present when the YAML is
invalid). MIT licence, in `LICENSE` beside this file.

It tests the YAML reader (T675, design/yaml.md):
test/convert/yaml_suite_test.exs, with the cases it refuses on purpose
listed in test/fixtures/yaml-test-suite-exceptions.txt. node-dextrin
and php-dextrin read this same copy.
