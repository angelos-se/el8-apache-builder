%{!?pkgprefix:%global pkgprefix myorg}
%{!?pkg_version:%global pkg_version 2.4.72}
%{!?pkg_seq:%global pkg_seq 1}
%{!?apr_version:%global apr_version 1.7.4}
%{!?aprutil_version:%global aprutil_version 1.6.3}
%global __provides_exclude_from ^/opt/%{pkgprefix}/
%global __requires_exclude_from ^/opt/%{pkgprefix}/
%global debug_package %{nil}
%global _build_id_links none

Name:           %{pkgprefix}-httpd
Version:        %{pkg_version}
Release:        %{pkg_seq}%{?dist}
Summary:        Pinned Apache httpd with bundled APR for %{pkgprefix} appliances
License:        Apache-2.0
URL:            https://httpd.apache.org/
Source0:        httpd-%{version}.tar.gz
Source1:        apr-%{apr_version}.tar.gz
Source2:        apr-util-%{aprutil_version}.tar.gz
BuildRequires:  gcc make autoconf automake libtool pkgconf-pkg-config
BuildRequires:  pcre2-devel expat-devel zlib-devel %{pkgprefix}-openssl-devel
Requires:       %{pkgprefix}-openssl libnghttp2 pcre2 expat zlib

%description
Apache httpd 2.4.x built from a pinned tag with bundled APR/APR-util and
linked against /opt/%{pkgprefix}/openssl. Serves the appliance yum repo.

%prep
%setup -q -n httpd-%{version}
tar -xzf %{SOURCE1} -C srclib
mv srclib/apr-%{apr_version} srclib/apr
tar -xzf %{SOURCE2} -C srclib
mv srclib/apr-util-%{aprutil_version} srclib/apr-util
./buildconf

%build
export PKG_CONFIG_PATH=/opt/%{pkgprefix}/openssl/lib64/pkgconfig
export LDFLAGS="-Wl,-rpath=/opt/%{pkgprefix}/openssl/lib64 -Wl,-rpath=/opt/%{pkgprefix}/httpd/lib -Wl,--disable-new-dtags"
./configure \
    --prefix=/opt/%{pkgprefix}/httpd \
    --with-included-apr \
    --with-ssl=/opt/%{pkgprefix}/openssl \
    --with-pcre=/usr/bin/pcre2-config \
    --with-expat=/usr \
    --with-mpm=event \
    --enable-ssl \
    --enable-http2 \
    --enable-so \
    --enable-mods-shared=all
make %{?_smp_mflags}

%install
make install DESTDIR=%{buildroot}
rm -rf %{buildroot}/opt/%{pkgprefix}/httpd/manual
cat > %{buildroot}/opt/%{pkgprefix}/httpd/conf/httpd.conf <<EOF
ServerRoot "/opt/%{pkgprefix}/httpd"
ServerName localhost:8080
Listen 0.0.0.0:8080
Listen 0.0.0.0:8081
PidFile /data/.run/httpd.pid
ScoreBoardFile /data/.run/httpd.scoreboard
ErrorLog "|/bin/sh -c 'exec /bin/cat >&2'"
LogFormat "%h %l %u %t %r %>s %b" combined
CustomLog "|/bin/cat" combined
LogLevel warn

LoadModule unixd_module modules/mod_unixd.so
LoadModule authz_core_module modules/mod_authz_core.so
LoadModule authz_host_module modules/mod_authz_host.so
LoadModule dir_module modules/mod_dir.so
LoadModule log_config_module modules/mod_log_config.so
LoadModule mime_module modules/mod_mime.so
LoadModule alias_module modules/mod_alias.so
LoadModule autoindex_module modules/mod_autoindex.so
LoadModule ssl_module modules/mod_ssl.so
LoadModule http2_module modules/mod_http2.so

DocumentRoot "/data/repo"
<Directory "/data/repo">
    Options FollowSymLinks Indexes
    Require all granted
</Directory>

<VirtualHost *:8080>
    ServerName localhost:8080
</VirtualHost>

<VirtualHost *:8081>
    ServerName localhost:8081
    SSLEngine on
    Protocols h2 http/1.1
    SSLCertificateFile /data/.run/tls.crt
    SSLCertificateKeyFile /data/.run/tls.key
</VirtualHost>
EOF

%files
%defattr(-,root,root,-)
/opt/%{pkgprefix}/httpd

%changelog
* Sat Dec 26 2026 Appliance Builder <builder@localhost> - %{version}-%{pkg_seq}
- Initial pinned build with bundled APR/APR-util.
