# Reader fidelity corpus

Synthetic messages in the shape of common mail (spec/11 "Reader
fidelity"). The wording is original, every address is under a reserved
example domain, and no real brand or template is copied.

`baseline.txt` is what `cargo xtask reader-fidelity` reports over them.
After a change to the reader that is meant, write it again and review the
difference:

```sh
cargo xtask reader-fidelity fixtures/fidelity --out fixtures/fidelity/baseline.txt
```
