Name:           bounce-bash
Version:        0.1.0
Release:        1
Summary:        Nokia-Bounce-style neon arcade terminal game in pure Bash

License:        MIT
URL:            https://github.com/PrashantSinghTomar8695/bounce_game
Source0:        %{name}-%{version}.tar.gz
BuildArch:      noarch

Requires:       bash >= 4.0
Requires:       ncurses
Requires:       coreutils

%description
Bounce Bash is a Nokia-Bounce-style neon arcade platformer written in pure
Bash 4+ with zero external runtime dependencies beyond standard terminal
utilities. Includes 3 handcrafted levels, endless procedural themed levels,
custom .lvl pack support, and Unicode/ASCII/monochrome rendering modes.

%prep
%setup -q

%build
# Pure Bash script; nothing to compile.

%install
install -d -m 0755 %{buildroot}%{_bindir}
install -d -m 0755 %{buildroot}%{_datadir}/%{name}
install -d -m 0755 %{buildroot}%{_datadir}/%{name}/assets

install -m 0755 bounce_bash.sh %{buildroot}%{_datadir}/%{name}/bounce_bash.sh
install -m 0644 assets/neon_*.sh %{buildroot}%{_datadir}/%{name}/assets/

cat > %{buildroot}%{_bindir}/%{name} <<'EOF'
#!/usr/bin/env bash
exec /usr/share/bounce-bash/bounce_bash.sh "$@"
EOF
chmod 0755 %{buildroot}%{_bindir}/%{name}

%check
bash -n %{buildroot}%{_bindir}/%{name}
bash -n %{buildroot}%{_datadir}/%{name}/bounce_bash.sh
bash tests/test_assets.sh
( set -o nounset; source %{buildroot}%{_datadir}/%{name}/assets/neon_assets.sh && bounce_assets_init )

%files
%license LICENSE
%doc README.md
%{_bindir}/%{name}
%dir %{_datadir}/%{name}
%{_datadir}/%{name}/bounce_bash.sh
%dir %{_datadir}/%{name}/assets
%{_datadir}/%{name}/assets/*.sh

%changelog
* Mon Dec 21 2026 Prashant Singh Tomar <163102174+PrashantSinghTomar8695@users.noreply.github.com> - 0.1.0-1
- Initial RPM package for Bounce Bash
