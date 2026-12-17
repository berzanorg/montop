# montop

A terminal system monitor for Monad nodes.

It is built with static allocation, deterministic simulation testing, io_uring and TigerStyle.

It runs on validators and full nodes using less than 1 MiB of memory and 5 KB/s of SSH traffic.

![montop screenshot](docs/screenshot.png)

## Install

It runs on x86_64 Linux 6.8 or newer. Download the package and install it if its hash matches:

```console
version=0.1.0
hash=bb347e5853546779c9968aa745a281d26dcf7a654aa104061fde82855eb06703
file=montop_${version}_amd64.deb

curl -fLO https://github.com/berzanorg/montop/releases/download/$version/$file
echo "$hash  $file" | sha256sum -c && sudo apt install ./$file
rm $file
```

Run it with `montop`.

> You can remove it with `sudo apt remove montop`.

## Documentation

- [Usage](docs/usage.md) explains how to run `montop`, read its values and fix its errors.
- [Development](docs/development.md) explains how to build, test and check `montop` before commits.
- [Architecture](docs/architecture.md) explains how `montop` works inside and its efficiency.
- [Style](docs/style.md) lists the rules for names, comments, commits and tests.
