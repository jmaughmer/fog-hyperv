%global gem_name fog-hyperv
%global gem_version 0.3.0

Name:           rubygem-%{gem_name}
Version:        %{gem_version}
Release:        1%{?dist}
Summary:        Fog provider for Microsoft Hyper-V
License:        MIT
URL:            https://rubygems.org/gems/%{gem_name}
Source0:        https://rubygems.org/downloads/%{gem_name}-%{version}.gem
BuildArch:      noarch

BuildRequires:  ruby-devel
BuildRequires:  rubygems-devel

Requires:       ruby(rubygems)
Requires:       rubygem(fog-core) >= 2.0
Requires:       rubygem(fog-core) < 3
# Keep fog-json below 1.4: newer releases require json >= 2.19 and conflict
# with rbvmomi2's json ~> 2.3 dependency on Foreman 3.19 / Katello 4.21.
Requires:       rubygem(fog-json) >= 1.0
Requires:       rubygem(fog-json) < 1.4
Requires:       rubygem(json) < 3
Requires:       rubygem(logging) >= 2.0
Requires:       rubygem(logging) < 3
Requires:       rubygem(winrm) >= 2.0
Requires:       rubygem(winrm) < 3

%description
Fog Hyper-V provides the fog cloud abstractions for managing Microsoft
Hyper-V hosts, failover clusters, and SCVMM-managed virtual machines over
WinRM.

%prep
%setup -q -c -T -a 0

%install
# Do not let a restrictive build umask leave gem files unreadable by
# foreman or foreman-proxy.
umask 0022
mkdir -p %{buildroot}%{gem_dir}
gem install --local --install-dir %{buildroot}%{gem_dir} \
    --force --no-document %{SOURCE0}
find %{buildroot}%{gem_dir} -type d -exec chmod 0755 {} +
find %{buildroot}%{gem_dir} -type f -exec chmod 0644 {} +

%files
%defattr(-, root, root, -)
%dir %{gem_dir}
%{gem_instdir}
%{gem_cache}
%{gem_spec}

%changelog
* Wed Dec 30 2026 Fog Hyper-V Packagers - 0.3.0-1
- Initial EL9 noarch RPM packaging.
