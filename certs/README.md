# SSL Certificates

**Do not commit any private keys to your repo.**

This file documents notes about our SSL configuration.

## Let's Encrypt

Let's Encrypt is a free certificate authority. This section describes our setup and the renewals process. We run everything as the `cloud` user to minimize the need for root access.

Snap!Cloud runs on 2 servers right now, each with several hostnames and one certificate per hostname.

### High Level Setup

* `~/lets-encrypt` This stores the LetsEncrypt config and certs.
* A cron job checks daily if the certs need to be renewed
* Renewed certs are copied in `snapCloud/certs/` and the server is restarted.
* `bin/setup-lets-encrypt.sh` will do most of the setup.
* `bin/renew-certs.sh` is the nightly script.

```
mkdir ~/lets-encrypt/
cd ~
certbot certonly --webroot -w /home/cloud/snapCloud/html/ -d NEW.HOSTNAME \
  --config-dir lets-encrypt --logs-dir lets-encrypt --work-dir lets-encrypt
```

### Adding a hostname

Order matters: nginx will not start if a certificate file named in its config is missing.

1. Point the DNS record at the server.
2. Issue the certificate with the command above. Port 80 answers the challenge for any hostname.
3. Copy it into `certs/`: `bin/deploy-certs` copies everything in `~/lets-encrypt/live/` and reloads nginx.
4. Only then deploy the `server` block (`nginx.conf.d/ssl-production.conf` or `ssl-staging.conf`). Add the name to
   the robots map (`nginx.conf.d/snap-bot-mitigation.conf`) and to `cors.lua`.

Renewal needs nothing extra: `bin/renew-certs` renews every certificate and runs `bin/deploy-certs` when one changes.

## UC Berkeley Certs
First, generate a CSR and key using `openssl`. Use the EECS website to request a new cert. (You need an EECS account to do this; at least on Snap<em>!</em> team member should be able to do this.)

When generating a cert from UC Berkeley, there are many possible cert types.
We need to concatenate the proper files for nginx to be able to read them.
You need to include the individual cert along with the intermediate certs in a single file.

```
cp snap.berkeley.edu_cert.cer snap.berkeley.edu_combined.cer
echo '' >> snap.berkeley.edu_combined.cer
cat snap.berkeley.edu_interm-reversed.cer >> snap.berkeley.edu_combined.cer
```

The concatenation combined the cert for the main domain, i.e. `snap.berkeley.edu` along with certs for the intermediate domains, i.e. `snap.berkeley.edu` and `berkeley.edu`. Including the intermediate certs is a best practice.

Use the combined file as the `ssl_certificate` in the nginx configuration.
