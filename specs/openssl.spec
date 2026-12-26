%{!?pkgprefix:%global pkgprefix myorg}
%{!?pkg_version:%global pkg_version 3.5.10}
%{!?pkg_seq:%global pkg_seq 1}
%global __provides_exclude_from ^/opt/%{pkgprefix}/
%global __requires_exclude_from ^/opt/%{pkgprefix}/
%global debug_package %{nil}
%global _build_id_links none

Name:           %{pkgprefix}-openssl
Version:        %{pkg_version}
Release:        %{pkg_seq}%{?dist}
Summary:        Pinned OpenSSL for %{pkgprefix} appliances
License:        Apache-2.0
URL:            https://www.openssl.org/
Source0:        openssl-%{version}.tar.gz
BuildRequires:  gcc make perl perl-IPC-Cmd zlib-devel
Requires:       ca-certificates

%description
OpenSSL built from a pinned tag under /opt/%{pkgprefix}/openssl.
Uses DT_RPATH instead of ldconfig and does not follow EL crypto-policies.

%package devel
Summary:        Development files for %{name}
Requires:       %{name} = %{version}-%{release}

%description devel
Headers, static libraries, and pkg-config metadata for %{name}.

%prep
%setup -q -n openssl-%{version}

%build
export PKG_CONFIG_PATH=/opt/%{pkgprefix}/openssl/lib64/pkgconfig
./config \
    --prefix=/opt/%{pkgprefix}/openssl \
    --libdir=lib64 \
    --openssldir=/opt/%{pkgprefix}/openssl/ssl \
    shared no-docs \
    "LDFLAGS=-Wl,-rpath=/opt/%{pkgprefix}/openssl/lib64 -Wl,--disable-new-dtags"
make %{?_smp_mflags}

%install
make install_sw DESTDIR=%{buildroot}
make install_ssldirs DESTDIR=%{buildroot}
mkdir -p %{buildroot}/opt/%{pkgprefix}/openssl/ssl
rm -f %{buildroot}/opt/%{pkgprefix}/openssl/bin/c_rehash
rm -rf %{buildroot}/opt/%{pkgprefix}/openssl/ssl/certs \
       %{buildroot}/opt/%{pkgprefix}/openssl/ssl/misc
ln -sfn /etc/pki/tls/certs %{buildroot}/opt/%{pkgprefix}/openssl/ssl/certs
ln -sfn /etc/pki/tls/cert.pem %{buildroot}/opt/%{pkgprefix}/openssl/ssl/cert.pem

%files
%defattr(-,root,root,-)
/opt/%{pkgprefix}/openssl/bin/openssl
/opt/%{pkgprefix}/openssl/lib64/libcrypto.so.3*
/opt/%{pkgprefix}/openssl/lib64/libssl.so.3*
/opt/%{pkgprefix}/openssl/lib64/engines-3
/opt/%{pkgprefix}/openssl/lib64/ossl-modules
/opt/%{pkgprefix}/openssl/ssl

%files devel
%defattr(-,root,root,-)
/opt/%{pkgprefix}/openssl/include
/opt/%{pkgprefix}/openssl/lib64/libcrypto.so
/opt/%{pkgprefix}/openssl/lib64/libssl.so
/opt/%{pkgprefix}/openssl/lib64/*.a
/opt/%{pkgprefix}/openssl/lib64/pkgconfig
/opt/%{pkgprefix}/openssl/lib64/cmake

%changelog
* Sat Dec 26 2026 Appliance Builder <builder@localhost> - %{version}-%{pkg_seq}
- Initial pinned build.
