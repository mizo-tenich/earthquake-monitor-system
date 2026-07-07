# Cross-account DNS + ACM (prod) — guía técnica exacta

Guía precisa de **exactamente** cómo publicar la app de **prod** en
`earthquake.miz0.com` cuando la zona `miz0.com` vive en **otra cuenta** (dev).
Aplica solo a `DnsMode=external` (prod). En dev (`managed`) esto es automático.

- Cuenta **prod** (demo): despliega ALB/ECS/RDS. No es dueña de `miz0.com`.
- Cuenta **dev** (`520999258244`): dueña de la hosted zone `miz0.com`
  (`Z062503836TENG2XQULXV`).
- Dominio de la app: `earthquake.miz0.com`.

Requiere **ambos perfiles** en la misma máquina: `earthquake-prod` (para emitir el
cert y desplegar) y `earthquake-dev` (para escribir en la zona `miz0.com`).

---

## Modelo mental (dos escrituras en la zona de dev)

```
ACM (cuenta prod)  ── pide cert earthquake.miz0.com ──►  te da un CNAME de validación
                                                         │  (escritura #1 en zona dev)
Route53 zona miz0.com (cuenta dev) ◄─────────────────────┘  → ACM ve el CNAME → cert ISSUED

ALB (cuenta prod) ── ya con el cert ──►  DNS = ...elb.amazonaws.com
                                          │  (escritura #2 en zona dev)
Route53 zona miz0.com (cuenta dev) ◄──────┘  CNAME earthquake.miz0.com → ALB  → go-live
```

Dos hechos de AWS obligan esto: (1) **un cert ACM solo lo usa un ALB de su misma
cuenta+región** → se emite en prod; (2) **la validación por DNS y el record público**
deben ir en la zona autoritativa de `earthquake.miz0.com` = `miz0.com`, que está en dev.

---

## Paso 0 — Preparación (antes de la junta)

```bash
# Ambos perfiles deben resolver (región us-east-2):
aws sts get-caller-identity --profile earthquake-prod
aws sts get-caller-identity --profile earthquake-dev     # -> 520999258244

# La cuenta prod NO debe estar bloqueada por SCP:
./scripts/preflight.sh prod                              # -> PREFLIGHT PASS
```
**Recomendado: pre-stagea el certificado el día antes.** Haz el Paso 2 completo
(emitir + validar) con anticipación. El cert queda `ISSUED` y `deploy.sh prod cert`
lo **reutiliza**, así en vivo te ahorras la espera de validación (minutos).

`config/prod.env` ya trae: `DEV_HOSTED_ZONE_ID=Z062503836TENG2XQULXV`,
`DEV_PROFILE_NAME=earthquake-dev`, `DOMAIN_NAME=earthquake.miz0.com`,
`DNS_MODE=external`.

---

## Paso 1 — Bootstrap + build (en prod)

```bash
./scripts/deploy.sh prod bootstrap    # ECR + S3 + CodeBuild (cuenta prod)
./scripts/deploy.sh prod build        # imagen -> ECR, lambda -> S3 (cuenta prod)
```
Sin DNS todavía; solo prepara artefactos en la cuenta prod.

---

## Paso 2 — Emitir y validar el certificado (escritura #1 en dev)

```bash
./scripts/deploy.sh prod cert
```
Qué hace el subcomando (en la cuenta **prod**, us-east-2):
1. Busca un cert existente para `earthquake.miz0.com`; si no hay, ejecuta
   `aws acm request-certificate --domain-name earthquake.miz0.com --validation-method DNS`
   → devuelve un **CertificateArn** en estado `PENDING_VALIDATION`.
2. Lee el **record de validación** que genera ACM:
   `aws acm describe-certificate ... --query 'Certificate.DomainValidationOptions[0].ResourceRecord'`
   → `{ Name: _<hash>.earthquake.miz0.com, Type: CNAME, Value: _<hash>.<hash>.acm-validations.aws. }`
3. Escribe `build/prod-cert-validation.json` (un change-batch UPSERT) y te **imprime**
   el comando exacto para la cuenta dev y el `acm wait`.

`build/prod-cert-validation.json` se ve así:
```json
{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{
  "Name":"_<hash>.earthquake.miz0.com","Type":"CNAME","TTL":300,
  "ResourceRecords":[{"Value":"_<hash>.<hash>.acm-validations.aws."}]}}]}
```

Ahora **tú** ejecutas (perfil **dev**, escribes en `miz0.com`):
```bash
CHANGE=$(aws route53 change-resource-record-sets --profile earthquake-dev \
  --hosted-zone-id Z062503836TENG2XQULXV \
  --change-batch file://build/prod-cert-validation.json \
  --query 'ChangeInfo.Id' --output text)

# (opcional, determinista) espera a que Route53 propague el cambio a INSYNC:
aws route53 wait resource-record-sets-changed --id "$CHANGE" --profile earthquake-dev

# espera a que ACM valide (contra la cuenta PROD):
aws acm wait certificate-validated \
  --certificate-arn "$(cat build/prod.cert)" \
  --profile earthquake-prod --region us-east-2
```

**Verificación:**
```bash
# el CNAME de validación ya resuelve:
dig +short CNAME _<hash>.earthquake.miz0.com
# el cert quedó emitido:
aws acm describe-certificate --certificate-arn "$(cat build/prod.cert)" \
  --profile earthquake-prod --region us-east-2 --query 'Certificate.Status'   # -> "ISSUED"
```
> ⚠️ **Nunca borres el CNAME de validación**: ACM lo usa para **renovar** el cert
> automáticamente. Si lo borras, el cert deja de renovarse.

---

## Paso 3 — Desplegar la infra (usa el cert ISSUED, sin tocar DNS)

```bash
./scripts/deploy.sh prod infra
```
- `resolve_dns_params` (external) localiza el cert **ISSUED** para el dominio y lo
  pasa como `CertificateArn`; pone `HostedZoneId=''`.
- En `compute.yaml`, `IsManaged=false` → **no** se crea el recurso `Certificate`
  ni el `DnsRecord`. El HTTPS listener usa `!If [IsManaged, !Ref Certificate, !Ref CertificateArn]`
  → tu cert pre-emitido. El stack levanta el ALB con TLS y **cero registros Route53**.
- Al final imprime los outputs, incluido `LoadBalancerDnsName`.

Obtén el DNS del ALB (lo usará el Paso 4):
```bash
aws cloudformation describe-stacks --stack-name earthquake-monitor-prod \
  --profile earthquake-prod --region us-east-2 \
  --query "Stacks[0].Outputs[?OutputKey=='LoadBalancerDnsName'].OutputValue" --output text
# -> earthquake-monitor-prod-alb-XXXXXXXX.us-east-2.elb.amazonaws.com
```

---

## Paso 4 — Publicar el dominio (escritura #2 en dev, go-live)

```bash
./scripts/deploy.sh prod dns
```
Genera `build/prod-app-dns.json` (CNAME `earthquake.miz0.com → ALB de prod`) e imprime
el comando. El JSON:
```json
{"Changes":[{"Action":"UPSERT","ResourceRecordSet":{
  "Name":"earthquake.miz0.com","Type":"CNAME","TTL":60,
  "ResourceRecords":[{"Value":"earthquake-monitor-prod-alb-XXXX.us-east-2.elb.amazonaws.com"}]}}]}
```
Ahora **tú** ejecutas (perfil **dev**):
```bash
CHANGE=$(aws route53 change-resource-record-sets --profile earthquake-dev \
  --hosted-zone-id Z062503836TENG2XQULXV \
  --change-batch file://build/prod-app-dns.json \
  --query 'ChangeInfo.Id' --output text)
aws route53 wait resource-record-sets-changed --id "$CHANGE" --profile earthquake-dev
```
> Uso **CNAME** (no Alias A) porque un Alias cross-account a un ELB es engorroso
> (necesita el canonical zone id del ELB y la consola lo bloquea). Un CNAME al
> hostname del ALB simplemente funciona; `earthquake.miz0.com` es subdominio (no apex),
> así que CNAME es válido. TTL 60s para cortar rápido.

**Verificación go-live:**
```bash
dig +short earthquake.miz0.com                 # -> el hostname del ALB / IPs
curl -s https://earthquake.miz0.com/health/live  # -> {"status":"alive"}
# inspecciona el cert servido:
openssl s_client -connect earthquake.miz0.com:443 -servername earthquake.miz0.com </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

---

## Paso 5 — Datos y verificación final

```bash
./scripts/deploy.sh prod backfill
./scripts/deploy.sh prod verify
```

---

## Hacerlo 100% a mano (sin el script) — para entenderlo a fondo

```bash
export AWS_DEFAULT_REGION=us-east-2
# 1) emitir
ARN=$(aws acm request-certificate --profile earthquake-prod \
  --domain-name earthquake.miz0.com --validation-method DNS \
  --query CertificateArn --output text)
# 2) leer el record de validación
aws acm describe-certificate --profile earthquake-prod --certificate-arn "$ARN" \
  --query 'Certificate.DomainValidationOptions[0].ResourceRecord'
#   -> { "Name": "_x.earthquake.miz0.com", "Type": "CNAME", "Value": "_y.acm-validations.aws." }
# 3) crear ese CNAME en la zona de dev (arma el change-batch con Name/Value de arriba)
aws route53 change-resource-record-sets --profile earthquake-dev \
  --hosted-zone-id Z062503836TENG2XQULXV --change-batch '{"Changes":[{"Action":"UPSERT",
  "ResourceRecordSet":{"Name":"_x.earthquake.miz0.com","Type":"CNAME","TTL":300,
  "ResourceRecords":[{"Value":"_y.acm-validations.aws."}]}}]}'
# 4) esperar ISSUED, desplegar infra pasando CertificateArn=$ARN, y luego el CNAME final.
```

---

## Verificación rápida (cheat-sheet)
| Qué | Comando |
|-----|---------|
| CNAME de validación propagó | `dig +short CNAME _<hash>.earthquake.miz0.com` |
| Cert emitido | `aws acm describe-certificate --certificate-arn <arn> --profile earthquake-prod --query Certificate.Status` |
| Dominio apunta al ALB | `dig +short earthquake.miz0.com` |
| App viva por HTTPS | `curl -s https://earthquake.miz0.com/health/live` |
| Cert servido correcto | `openssl s_client -connect earthquake.miz0.com:443 -servername earthquake.miz0.com </dev/null \| openssl x509 -noout -subject -dates` |

## Gotchas / FAQ
- **Perfil equivocado:** las escrituras Route53 van con `--profile earthquake-dev`
  (la zona está en dev). Emitir cert / `acm wait` / `infra` van con `earthquake-prod`.
- **No borres el CNAME de validación** (rompe la auto-renovación del cert).
- **Región:** el cert debe estar en `us-east-2` (misma que el ALB). *(Solo CloudFront exigiría us-east-1; aquí es ALB.)*
- **Propagación:** si `curl` falla justo tras el Paso 4, espera 1–2 min y revisa con `dig`.
- **SCP:** si `preflight.sh prod` no da PASS, la cuenta no sirve; nada de esto corre.
- **Idempotencia:** `Action: UPSERT` → correr los comandos dos veces no duplica; actualiza.

## Teardown (limpiar lo cross-account)
`./scripts/deploy.sh prod destroy` borra los stacks de prod. Aparte, en la zona de
**dev** quita (si ya no los usarás) el CNAME final `earthquake.miz0.com` y, solo si
retiras el cert, el CNAME de validación; y borra el cert en ACM (prod) si no se usa.
