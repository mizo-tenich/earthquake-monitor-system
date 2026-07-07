# Earthquake Monitor — Deep Technical Study Pack (mega-doc)

> **Propósito.** Documento único y autocontenido con TODO lo técnico del sistema,
> a bajo nivel, para dominarlo y responder preguntas de cualquier tipo en una
> presentación. Español con términos técnicos en inglés.

---

## 0. Instrucciones para la IA que genere material didáctico

Eres un instructor de SRE/Cloud. A partir de ESTE documento genera:
1. **Flashcards** (Anki) pregunta→respuesta por cada concepto y por cada recurso AWS.
2. **Quiz** de opción múltiple (fácil/medio/difícil) por sección.
3. **Guion de slides** (1 slide por subsección con bullets y "notas del ponente").
4. **Simulacro de entrevista técnica**: 60–90 min, preguntas encadenadas que suben
   de dificultad, con respuestas modelo y follow-ups.
5. **Diagramas** (Mermaid) de arquitectura, red, flujo de datos y de request.
Reglas: no inventes servicios ni parámetros que no estén aquí; cuando algo sea una
decisión de diseño, explica el *trade-off*; usa los números reales (CIDRs, SLOs,
tamaños) tal cual aparecen. Nivel objetivo del alumno: ingeniero que debe defender
el diseño ante SREs senior.

---

## 1. Visión general y ciclo de vida

**Qué es.** Sistema cloud-native en AWS (región **us-east-2**) que ingiere datos
sísmicos globales del feed público de **USGS**, los almacena en **PostgreSQL** y
los sirve por una API/web con tres features:
1. *Latest significant* — magnitud > 4.0 en las últimas 24 h.
2. *Weekly average* — promedio de sismos diarios en 7 días.
3. *Historical top-5* — los 5 mayores en 30 días.

**Principio rector:** la ruta de **lectura** (API) está **desacoplada** de la ruta
de **ingesta** (Lambda). Comparten solo la base de datos. Consecuencia clave: si
USGS cae, se degrada la *frescura* del dato, nunca la *disponibilidad* de la API.

**Diagrama de arquitectura.**
```mermaid
flowchart LR
  USGS[USGS feed] --> EB[EventBridge cada 5 min] --> L[Lambda ingest en VPC]
  L --> RDS[(RDS PostgreSQL Multi-AZ)]
  U[Cliente] -->|HTTPS| R53[Route53] --> ALB[ALB] --> ECS[ECS Fargate FastAPI x2] --> RDS
  L -. metricas .-> CW[CloudWatch]
  ECS -. logs/metricas .-> CW
```

**Ciclo de vida del DATO (ingesta):**
1. EventBridge dispara la Lambda cada 5 min (evento vacío).
2. La Lambda descarga el feed GeoJSON `all_day` de USGS (vía NAT).
3. Transforma cada *feature* a una fila y hace **UPSERT** por `id` en RDS.
4. Publica la métrica `IngestionLagSeconds` (frescura) en CloudWatch.

**Ciclo de vida de un REQUEST (lectura):**
1. El cliente resuelve `earthquake.miz0.com` por Route53 → IP del ALB.
2. El ALB termina **TLS** (cert ACM) y enruta al *target group*.
3. Una tarea Fargate (FastAPI/uvicorn) recibe el request, consulta RDS y responde JSON/HTML.
4. El ALB registra latencia/– códigos; CloudWatch los agrega para los SLIs.

---

## 2. Primer de servicios AWS usados (fundamentos → cómo los usamos)

- **VPC (Virtual Private Cloud):** red privada aislada y definida por software.
  Aquí `10.20.0.0/16`, en 2 Availability Zones, con 3 *tiers* de subnets.
- **Subnet:** rango de IPs atado a UNA AZ. *Pública* = con ruta a Internet vía IGW;
  *privada* = salida por NAT; *aislada* = sin ruta a Internet.
- **Internet Gateway (IGW):** puerta bidireccional entre la VPC y el Internet;
  la usan las subnets públicas (ALB, NAT).
- **NAT Gateway:** permite **salida** a Internet desde subnets privadas (p. ej. la
  Lambda hacia USGS) sin permitir **entrada**. Uno por AZ para HA.
- **Security Group (SG):** firewall *stateful* a nivel de ENI (instancia/tarea).
  Permite reglas *allow*; el retorno se permite automáticamente.
- **NACL:** firewall *stateless* a nivel de subnet (aquí usamos las default; el
  control fino lo hacen los SGs).
- **ALB (Application Load Balancer):** balanceador L7 (HTTP/HTTPS); termina TLS,
  hace health checks y reparte a *targets*.
- **ECS + Fargate:** orquestador de contenedores; **Fargate** ejecuta tareas sin
  gestionar servidores (serverless containers).
- **ECR:** registro privado de imágenes Docker.
- **RDS (PostgreSQL):** base de datos relacional gestionada; **Multi-AZ** = réplica
  síncrona en otra AZ con failover automático.
- **Lambda:** ejecución de código serverless por evento; aquí en VPC para llegar a RDS.
- **EventBridge:** bus/scheduler de eventos; aquí una *rule* con `rate(5 minutes)`.
- **SQS:** cola de mensajes; aquí como **DLQ** para invocaciones fallidas.
- **Secrets Manager:** almacena y (opcionalmente) rota credenciales.
- **ACM:** emite/gestiona certificados TLS.
- **Route53:** DNS gestionado (hosted zones, records, alias).
- **CodeBuild:** build gestionado (aquí construye la imagen y el zip de Lambda).
- **CloudFormation:** IaC declarativa; *stacks* de recursos, *nested stacks*, `package`.
- **CloudWatch:** métricas, logs, alarmas y dashboards.

---

## 3. Networking a fondo (`templates/network.yaml`, 29 recursos)

### 3.1 CIDR y subnetting
VPC = `10.20.0.0/16` → 65 536 IPs. Las subnets se calculan con `Fn::Cidr`:
```yaml
CidrBlock: !Select [0, !Cidr [!Ref VpcCidr, 6, 8]]
```
`!Cidr [10.20.0.0/16, 6, 8]` = **6 bloques** con **8 bits de host** cada uno = seis
`/24`:
| idx | CIDR | Tier | AZ |
|-----|------|------|----|
| 0 | 10.20.0.0/24 | public  | a |
| 1 | 10.20.1.0/24 | public  | b |
| 2 | 10.20.2.0/24 | private | a |
| 3 | 10.20.3.0/24 | private | b |
| 4 | 10.20.4.0/24 | isolated| a |
| 5 | 10.20.5.0/24 | isolated| b |
Cada `/24` = 256 IPs; AWS reserva 5 por subnet → 251 usables.

### 3.2 Ruteo (route tables)
- **Public RT:** `0.0.0.0/0 → IGW`. Asociada a las 2 subnets públicas.
- **Private RT (una por AZ):** `0.0.0.0/0 → NAT de su AZ`. Así, si cae una AZ, la
  otra sigue con salida. (En modo `SingleNatGateway=true` ambas apuntan al mismo NAT.)
- **Isolated RT:** **sin** ruta `0.0.0.0/0`. El tier de datos no puede salir ni
  recibir de Internet. Defensa en profundidad.

### 3.3 Por qué 3 tiers
Aísla el *blast radius*: el ALB (expuesto) vive en public; el cómputo en private
(sin IP pública, solo alcanzable por el ALB); RDS en isolated (ni siquiera con ruta
a Internet). Un atacante que tome el ALB no “ve” la DB directamente.

### 3.4 VPC Flow Logs
Registra metadatos de todo el tráfico IP de la VPC a CloudWatch (auditoría/forense).
```yaml
VpcFlowLog:
  Type: AWS::EC2::FlowLog
  Properties: { ResourceId: !Ref Vpc, ResourceType: VPC, TrafficType: ALL, ... }
```

---

## 4. Seguridad de red — cadena de Security Groups (`security.yaml`, 7 recursos)

Regla de oro: **las reglas referencian SGs, no CIDRs** → nada queda expuesto más
allá del siguiente salto.
```
Internet ─(443/80)→ [ALB SG] ─(8000, source=ALB SG)→ [ECS SG] ─(5432, source=ECS SG)→ [RDS SG]
                                              [Lambda SG] ─(5432, source=Lambda SG)→ [RDS SG]
```
Ejemplo (ingreso a RDS solo desde ECS):
```yaml
RdsIngressFromEcs:
  Type: AWS::EC2::SecurityGroupIngress
  Properties:
    GroupId: !Ref RdsSecurityGroup
    IpProtocol: tcp
    FromPort: 5432
    ToPort: 5432
    SourceSecurityGroupId: !Ref EcsSecurityGroup
```
*Detalle de diseño:* las reglas de ingreso se declaran como recursos
`AWS::EC2::SecurityGroupIngress` **separados** para evitar dependencias circulares
entre SGs en CloudFormation.

---

## 5. Datos a fondo (`templates/data.yaml`, 5 recursos)

### 5.1 RDS PostgreSQL Multi-AZ
```yaml
Database:
  Type: AWS::RDS::DBInstance
  DeletionPolicy: Snapshot
  Properties:
    Engine: postgres
    EngineVersion: '16'
    DBInstanceClass: db.t4g.micro
    MultiAZ: true
    StorageType: gp3
    StorageEncrypted: true
    MasterUsername: '{{resolve:secretsmanager:...:username}}'
    MasterUserPassword: '{{resolve:secretsmanager:...:password}}'
    VPCSecurityGroups: [ !Ref RdsSecurityGroupId ]
    DBSubnetGroupName: !Ref DbSubnetGroup
    BackupRetentionPeriod: 7
    EnablePerformanceInsights: true
    EnableCloudwatchLogsExports: [ postgresql ]
```
- **Multi-AZ:** AWS mantiene un *standby* síncrono en otra AZ. En un fallo (host,
  AZ, mantenimiento) hace **failover** cambiando el DNS del endpoint al standby
  (~60–120 s). No es escalado de lectura (para eso son las *read replicas*).
- **`DeletionPolicy: Snapshot`:** al borrar el stack se guarda un snapshot final.
- **Cifrado at rest** con KMS; **in transit** forzado por el parameter group.
- **Subnet group** = las subnets *isolated* (sin Internet).

### 5.2 TLS obligatorio
```yaml
DbParameterGroup:
  Properties: { Family: postgres16, Parameters: { rds.force_ssl: '1' } }
```
`rds.force_ssl=1` rechaza conexiones no-TLS. Cliente conecta con `ssl_context`.

### 5.3 Secreto gestionado
```yaml
DbSecret:
  Type: AWS::SecretsManager::Secret
  Properties:
    GenerateSecretString:
      SecretStringTemplate: '{"username":"eqadmin"}'
      GenerateStringKey: password
      PasswordLength: 32
      ExcludePunctuation: true
```
Password autogenerado; **sin `Name` fijo** (evita colisión con la ventana de
recuperación de borrado al re-desplegar). `SecretTargetAttachment` inyecta host/
puerto/dbname de vuelta al secreto tras crear la DB.

### 5.4 Esquema e índices (`db/schema.sql`)
```sql
CREATE TABLE earthquakes (
  id TEXT PRIMARY KEY,              -- USGS event id (idempotencia)
  magnitude DOUBLE PRECISION,
  place TEXT,
  event_time TIMESTAMPTZ NOT NULL,
  updated_at TIMESTAMPTZ,
  longitude DOUBLE PRECISION, latitude DOUBLE PRECISION, depth DOUBLE PRECISION,
  tsunami INTEGER, felt INTEGER, url TEXT,
  ingested_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX idx_eq_event_time ON earthquakes (event_time DESC);
CREATE INDEX idx_eq_time_mag  ON earthquakes (event_time, magnitude);
```
- PK por `id` → el UPSERT es idempotente.
- `idx_eq_event_time` sirve los filtros “últimas 24 h / 7 d / 30 d”.
- `idx_eq_time_mag` acelera “top por magnitud dentro de una ventana”.

---

## 6. Ingesta a fondo (`templates/ingest.yaml` + `ingest/handler.py`)

### 6.1 Recursos
- **Lambda** (`python3.12`, 256 MB, timeout 120 s) en subnets **privadas** con el
  `LambdaSecurityGroup`. Alcanza USGS por NAT y RDS por la regla de SG.
- **EventBridge rule** `rate(5 minutes)` → invoca la Lambda (evento vacío).
- **SQS DLQ** (retención 14 d) + `MaximumRetryAttempts=1`: invocaciones async
  fallidas terminan en la cola para inspección/replay.
- **IAM role de mínimo privilegio:**
```yaml
Policies:
  - Statement:
    - { Effect: Allow, Action: secretsmanager:GetSecretValue, Resource: !Ref DbSecretArn }
    - { Effect: Allow, Action: sqs:SendMessage, Resource: !GetAtt IngestDlq.Arn }
    - { Effect: Allow, Action: cloudwatch:PutMetricData, Resource: '*',
        Condition: { StringEquals: { 'cloudwatch:namespace': EarthquakeMonitor } } }
ManagedPolicyArns: [ arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole ]
```
La managed policy da permisos de **ENI** (crear/borrar interfaces de red) que Lambda
necesita para correr en VPC, más logs.

### 6.2 Lógica (`handler.py`) — puntos clave
UPSERT idempotente:
```python
UPSERT = """
INSERT INTO earthquakes (id, magnitude, place, event_time, ...)
VALUES (:id, :magnitude, :place, :event_time, ...)
ON CONFLICT (id) DO UPDATE SET
  magnitude=EXCLUDED.magnitude, place=EXCLUDED.place, event_time=EXCLUDED.event_time,
  ..., ingested_at=now();
"""
```
Frescura + degradación elegante:
```python
except urllib.error.URLError as exc:      # USGS caído
    _publish_freshness(conn, 0)            # el lag crece → alarma de frescura
    raise                                  # → reintento → DLQ + alarma de error
```
`_publish_freshness` calcula `now - max(event_time)` en la DB y lo emite como
`IngestionLagSeconds`. La API sigue sirviendo el último dato bueno.

Backfill (carga histórica única): evento `{"backfill_days":30}` → recorre 30 días
día a día contra el *query API* de USGS (para no exceder el límite de 20 000
resultados por request) y hace UPSERT. Idempotente.

**Cold start en VPC:** la primera invocación tras inactividad crea una ENI y puede
tardar/fallar la primera conexión; por eso el backfill largo se ejecuta con
`--cli-read-timeout 180` y el flujo tolera reintentos.

---

## 7. Compute a fondo (`templates/compute.yaml`, 15 recursos)

### 7.1 ALB + listeners + target group
- **ALB** internet-facing en subnets públicas.
- **HTTPS listener (443)** con política `ELBSecurityPolicy-TLS13-1-2-2021-06` y el
  certificado (gestionado o pre-emitido según `DnsMode`).
- **HTTP listener (80)** → **redirect 301** a HTTPS.
- **Target group** tipo `ip` (Fargate/awsvpc), health check `GET /health/live`
  cada 15 s, 2 OK → healthy, 3 fallos → unhealthy.

### 7.2 ECS Service + Task Definition
```yaml
TaskDefinition:
  Properties:
    Cpu: '512'            # 0.5 vCPU
    Memory: '1024'        # 1 GB
    NetworkMode: awsvpc   # cada tarea con su ENI/IP
    ContainerDefinitions:
      - Name: api
        Image: <ECR>:<tag>
        Secrets:                              # inyección desde Secrets Manager
          - { Name: DB_USER,     ValueFrom: '<secretArn>:username::' }
          - { Name: DB_PASSWORD, ValueFrom: '<secretArn>:password::' }
        HealthCheck: { Command: [CMD-SHELL, "python -c ...urlopen(/health/live)"] }
```
- **`awsvpc`:** cada tarea recibe su propia ENI en subnet privada, sin IP pública.
- **Secrets injection:** el *execution role* lee el secreto al arrancar y lo pone
  como variable de entorno; nunca queda en texto en la task def.
- **Service:** `DesiredCount=2` en 2 AZs; `DeploymentCircuitBreaker { Enable, Rollback }`
  → si un despliegue no estabiliza, revierte solo. `MinHealthyPercent=100/Max=200`
  → despliegue *rolling* sin bajar capacidad.

### 7.3 Auto scaling (fórmula target-tracking)
Dos políticas:
- **CPU** objetivo 60%: ECS ajusta tareas para mantener CPU media ≈ 60%.
- **ALB requests/target** objetivo 1000: `desired ≈ ceil(total_req_por_target / 1000)`.
Target tracking usa alarmas ocultas y escala *out* rápido / *in* lento (cooldowns 60 s).

---

## 8. La aplicación (`app/`)

### 8.1 Endpoints y SQL (`app/main.py`, FastAPI)
```python
@app.get("/api/v1/quakes/significant")     # M>4 últimas 24h
def significant():
    return query("""SELECT id,magnitude,place,event_time,...
      FROM earthquakes WHERE magnitude>4.0 AND event_time>=now()-interval '24 hours'
      ORDER BY event_time DESC""")

@app.get("/api/v1/quakes/weekly-average")  # promedio diario 7d
# SELECT date_trunc('day',event_time) day, count(*) ... GROUP BY 1  → total/7.0

@app.get("/api/v1/quakes/top")             # top-5 en 30d
# SELECT ... ORDER BY magnitude DESC NULLS LAST LIMIT :limit
```
- **Health model:** `/health/live` (sin dependencias, para el health check del ALB
  y del contenedor) vs `/health/ready` (verifica DB y expone `data_freshness_seconds`).
  Separarlos evita que un blip de DB mate tareas sanas.
- **Driver `pg8000`** (PostgreSQL puro-Python): el MISMO código corre en el
  contenedor y, *vendored*, en el zip de la Lambda (sin wheels compiladas ni layers).
- **Degradación en UI:** si `data_freshness_seconds > 900`, la página muestra un
  banner de “datos desactualizados”.

### 8.2 Contenedor (`app/Dockerfile`)
```dockerfile
FROM python:3.12-slim
WORKDIR /app
COPY requirements.txt . && RUN pip install -r requirements.txt
COPY main.py .
RUN chmod 0644 main.py          # el usuario no-root debe poder LEER el módulo
RUN useradd --system --uid 10001 appuser
USER appuser                    # no-root = superficie de ataque menor
CMD ["uvicorn","main:app","--host","0.0.0.0","--port","8000"]
```
*Bug real aprendido:* sin `chmod 0644`, `appuser` no podía leer `main.py`
(`PermissionError`) → el contenedor salía con código 1 → el circuit breaker hacía
rollback de TODO el stack. Lección: permisos de archivo + usuario no-root en el build.

---

## 9. Build & entrega (`templates/build.yaml` + `buildspec.yml`)

- **build.yaml** crea: ECR repo (scan on push, `EmptyOnDelete`, lifecycle 10
  imágenes), bucket S3 de artefactos (SSE + public-access-block), y un **CodeBuild**
  (`standard:7.0`, `PrivilegedMode: true` para Docker-in-Docker) con rol de mínimo
  privilegio.
- **buildspec.yml** (corre en CodeBuild):
```yaml
phases:
  pre_build:  { commands: [ "aws ecr get-login-password | docker login ..." ] }
  build:      { commands: [ "docker build -t $ECR_URI:$IMAGE_TAG app",
                            "pip install -r ingest/requirements.txt -t build/lambda",
                            "cp ingest/handler.py build/lambda && (cd build/lambda && zip -qr ../ingest.zip .)" ] }
  post_build: { commands: [ "docker push $ECR_URI:$IMAGE_TAG",
                            "aws s3 cp build/ingest.zip s3://$ARTIFACTS_BUCKET/lambda/ingest-$IMAGE_TAG.zip" ] }
```
*Por qué CodeBuild:* el host de despliegue no necesita Docker ni Python; el build es
reproducible y con permisos IAM acotados. Fácil de graduar a un pipeline.

---

## 10. IaC a fondo (`templates/root.yaml` + CloudFormation)

- **Nested stacks:** `root.yaml` orquesta 6 stacks hijos (network, security, data,
  ingest, compute, observability) vía `AWS::CloudFormation::Stack` con `TemplateURL`.
- **`aws cloudformation package`** sube cada template hijo a S3 y reescribe los
  `TemplateURL` a URLs de S3 → produce `packaged.yaml` para `deploy`.
- **Cross-stack wiring:** las salidas de un stack alimentan parámetros de otro:
  `HostedZoneId: !GetAtt NetworkStack.Outputs.VpcId`, etc.
- **Intrinsic functions** usadas: `!Ref`, `!GetAtt`, `!Sub`, `!Select`, `!GetAZs`,
  `!Cidr`, `!If`, `!Equals`, `!Join`.
- **Conditions** para el modo DNS:
```yaml
Conditions: { IsManaged: !Equals [!Ref DnsMode, managed] }
Certificate: { Type: AWS::CertificateManager::Certificate, Condition: IsManaged, ... }
HttpsListener:
  Certificates: [ { CertificateArn: !If [IsManaged, !Ref Certificate, !Ref CertificateArn] } ]
```
- **`CAPABILITY_NAMED_IAM`** (crea roles) y **`CAPABILITY_AUTO_EXPAND`** (nested).
- **Orden/rollback:** un fallo en cualquier stack hijo hace rollback del root; RDS
  (Multi-AZ) es lo más lento en crear/borrar (~10–15 min).

---

## 11. Multi-ambiente y DNS cross-account

| | dev | prod |
|---|---|---|
| Cuenta | 520999258244 | otra (distinta) |
| Perfil | `earthquake-dev` | `earthquake-prod` |
| Dominio | `earthquake-dev.miz0.com` | `earthquake.miz0.com` |
| `DnsMode` | `managed` | `external` |
| Zona `miz0.com` | en esta cuenta | en la cuenta **dev** |
| Sizing | prod-grade (idéntico) | prod-grade |

- **managed (dev):** el stack crea el cert ACM (validado por DNS en la misma cuenta)
  y el alias Route53 automáticamente.
- **external (prod):** el cert se emite en prod pero se **valida** agregando un CNAME
  en la zona de **dev**; y el record final `earthquake.miz0.com → ALB de prod` también
  se crea en la zona de dev. Los certs no cruzan cuentas; la zona vive en otra cuenta
  → estos 2 pasos son manuales y explícitos (el script imprime los comandos
  `aws route53 ... --profile earthquake-dev` listos para copiar).

---

## 12. SRE a fondo — SLI/SLO, Error Budget, alarmas

### 12.1 SLIs / SLOs (ventana 28 días)
| SLI | Definición | SLO | Fuente |
|-----|-----------|-----|--------|
| Disponibilidad API | requests no-5xx / total | **99.9%** | ALB `HTTPCode_Target_5XX_Count`, `RequestCount` |
| Latencia API | % requests < 400 ms | **95%** | ALB `TargetResponseTime` p95 |
| Frescura ingesta | % ventanas 5-min con lag ≤ 15 min | **99%** | métrica custom `IngestionLagSeconds` |

### 12.2 Matemática del Error Budget
- Budget = `(1 - SLO) × ventana`. Para 99.9% en 28 días:
  `0.001 × 40 320 min ≈ 40.3 min` de “mal” permitido.
- Budget consumido = `(eventos malos / eventos totales) / (1 - SLO)`. 100% = SLO
  justo alcanzado.
- **Burn rate** = qué tan rápido consumes el budget. `burn = error_rate / (1-SLO)`.
  Ej.: 1% de 5xx → `0.01/0.001 = 10×` → agotaría 28 d de budget en ~2.8 días.

### 12.3 Alarma fast-burn (metric math real)
```yaml
ApiAvailabilityFastBurnAlarm:
  Metrics:
    - { Id: errors,   MetricStat: {...HTTPCode_Target_5XX_Count, Stat: Sum, Period: 300}, ReturnData: false }
    - { Id: requests, MetricStat: {...RequestCount, Stat: Sum, Period: 300}, ReturnData: false }
    - { Id: error_rate, Expression: '100 * (errors / (requests + 1))', ReturnData: true }
  Threshold: 1            # > 1% de 5xx en 5 min
  ComparisonOperator: GreaterThanThreshold
```
*Footgun aprendido:* una alarma con `Metrics` **no** puede llevar `Namespace` a
nivel superior (“Namespace should not be set if list of Metrics is set”).

Otras alarmas: latencia p95 > 0.4 s (3×5min), unhealthy hosts, **frescura**
`IngestionLagSeconds > 900` (treat-missing=missing para no falsear en el bootstrap),
errores de Lambda, profundidad de DLQ, RDS CPU > 80%, RDS free storage < 2 GiB.
Todo va a un **SNS topic** y a un **dashboard**.

### 12.4 Qué hacer cuando se agota el budget
Congelar features, redirigir esfuerzo a fiabilidad, postmortems blameless
obligatorios, revisar el SLO. Alarmas por *burn rate*, no por error suelto.

---

## 13. Resiliencia y modos de fallo

| Fallo | Comportamiento | Detección |
|-------|----------------|-----------|
| USGS caído | API sirve último dato; frescura crece | freshness + ingest-errors alarms |
| Ingesta falla repetido | mensaje a **DLQ** | ingest-dlq alarm |
| Evento duplicado | UPSERT idempotente (no dup) | por diseño |
| Tarea ECS unhealthy | ALB la saca, ECS la reemplaza | unhealthy-hosts alarm |
| Caída de una AZ | 2ª AZ sirve; RDS failover; NAT por AZ | métricas ELB/RDS |
| Mal despliegue | circuit breaker → rollback | eventos ECS |
| Dato viejo al usuario | banner de staleness en UI | `/health/ready` |

**Toil eliminado:** IaC 100%, ingesta automática, autoscaling, self-healing,
alarmas/dashboards (no polling), secretos gestionados, logs centralizados.

---

## 14. Costos y optimización
- Corriendo 24/7 ≈ **$0.20–0.25/hora** (2 NAT + RDS Multi-AZ `db.t4g.micro` + ALB +
  2 Fargate). NAT y RDS Multi-AZ dominan.
- Palancas: 1 solo NAT, Aurora Serverless v2, Fargate Spot, apagar off-hours,
  cachear endpoints hot (ElastiCache), read replica si crece la lectura.
- Teardown: `./scripts/deploy.sh <env> destroy` (deja snapshot final de RDS).

---

## 15. Operación (tooling)
- `scripts/deploy.sh <env> <cmd>`: `bootstrap|build|cert|infra|dns|backfill|verify|status|destroy|all`.
- `scripts/preflight.sh <env>`: prueba read-only 16 servicios → `PREFLIGHT PASS/FAIL`
  (detecta cuentas bloqueadas por **SCP** antes de desplegar).
- `scripts/destroy.sh <env>`: wrapper de teardown.
- Config por ambiente en `config/dev.env` / `config/prod.env` (no-secreto).
- Credenciales en `~/.aws/credentials` (perfiles), **nunca** en el repo.

---

## 16. Banco de Q&A (simulacro de entrevista)

**Arquitectura y decisiones**
1. *¿Por qué RDS y no DynamoDB?* Las features son agregaciones/orden (`AVG`,
   `ORDER BY magnitude`, ventanas temporales); un índice compuesto las sirve.
   DynamoDB requeriría scans o pre-cómputo.
2. *¿Por qué Fargate y no EC2/Lambda para la API?* Sin servidores que parchar/escalar
   (menos toil); un servicio HTTP de larga vida encaja mejor que cold starts de Lambda.
3. *¿Por qué nested CloudFormation y no CDK/Terraform?* Modular y portable solo con la
   AWS CLI; sin *bootstrap* (CDK) ni backend de estado (Terraform) en una cuenta nueva.
4. *¿Por qué construir en CodeBuild?* El host no necesita Docker/Python; build
   reproducible y con IAM acotado.
5. *¿Por qué desacoplar lectura de ingesta?* Para que una caída de USGS degrade
   frescura, no disponibilidad.

**Networking**
6. *¿Diferencia SG vs NACL?* SG stateful a nivel ENI (allow-only, retorno auto);
   NACL stateless a nivel subnet (allow/deny, requiere reglas de ida y vuelta).
7. *¿Por qué NAT por AZ?* Para que la salida a Internet sobreviva la caída de una AZ.
8. *¿Por qué el tier isolated no tiene ruta a Internet?* Defensa en profundidad: la DB
   no puede ser exfiltrada ni alcanzada desde fuera.
9. *¿Cómo se calcularon las subnets?* `Fn::Cidr[/16, 6, 8]` → seis `/24`, 2 por tier.
10. *¿Cómo llega la Lambda a USGS si está en subnet privada?* Por el NAT Gateway.

**Compute**
11. *¿Qué hace el deployment circuit breaker?* Si las nuevas tareas no estabilizan,
    revierte el despliegue automáticamente.
12. *¿Cómo escala la API?* Target-tracking por CPU (60%) y requests/target (1000).
13. *¿Cómo se inyectan las credenciales al contenedor?* El execution role lee el
    secreto de Secrets Manager al arrancar y lo pone como env var; no está en la task def.
14. *¿Por qué `awsvpc`?* Cada tarea tiene su ENI/IP en subnet privada; SGs por tarea.
15. *¿live vs ready?* live = sin dependencias (health check); ready = valida DB +
    reporta frescura. Evita matar tareas sanas por un blip de DB.

**Datos**
16. *¿Multi-AZ escala lecturas?* No; es HA (standby síncrono + failover). Para
    escalar lectura → read replica.
17. *¿Cómo evitas duplicados?* PK = USGS id + `ON CONFLICT DO UPDATE` (UPSERT).
18. *¿Cifrado?* At rest KMS; in transit `rds.force_ssl=1` + `ssl_context` en el cliente.
19. *¿Y si re-despliegas y el secreto “ya existe”?* Por eso el secreto NO tiene `Name`
    fijo: un nombre fijo queda en la ventana de recuperación de borrado y colisiona.
20. *¿Backups?* Automatizados 7 días + snapshot final por `DeletionPolicy: Snapshot`.

**Ingesta**
21. *¿Cada cuánto ingiere?* EventBridge cada 5 min.
22. *¿Qué pasa si una corrida falla?* Reintento (1) y luego DLQ; alarma de DLQ.
23. *¿Cómo mides frescura?* `IngestionLagSeconds = now - max(event_time)`, métrica custom.
24. *¿Qué es un cold start en VPC?* La primera invocación crea una ENI; puede añadir
    latencia y a veces falla la 1ª conexión → toleramos reintentos.
25. *¿Por qué backfill día a día?* El query API de USGS limita a 20 000 resultados/req.

**Seguridad / IAM**
26. *¿Cómo aplicas least privilege?* Cada rol nombra acciones y ARNs exactos (p. ej.
    la Lambda: un secreto, su DLQ, un namespace de métricas).
27. *¿Qué es un SCP y por qué importó?* Política de organización que **deniega** por
    encima de IAM; el sandbox de prueba bloqueaba CFN/ECR/RDS/ECS/S3 → deploy imposible.
28. *¿Cómo lo detectas antes?* `scripts/preflight.sh` prueba 16 servicios y da PASS/FAIL.
29. *¿Secretos en el repo?* Nunca; perfiles en `~/.aws/credentials`, config no-secreta en `config/`.

**IaC / DNS**
30. *¿Qué hace `cloudformation package`?* Sube templates hijos a S3 y reescribe TemplateURL.
31. *¿Cómo soportas dev y prod con el mismo IaC?* Parámetro `DnsMode` + Conditions:
    managed crea cert+alias; external usa cert pre-emitido y DNS externo.
32. *¿Por qué el DNS de prod es cross-account?* La zona `miz0.com` vive en dev; el cert
    se valida y el record final se crean en la zona de dev.
33. *¿Cómo validas un cert ACM por DNS en otra cuenta?* Agregando el CNAME de
    validación de ACM en la zona (en dev) y esperando `certificate-validated`.

**SRE**
34. *¿Tus SLIs/SLOs?* Disponibilidad 99.9%, latencia 95%<400ms, frescura 99%≤15min (28d).
35. *¿Cuánto es el error budget de 99.9%/28d?* ~40 minutos.
36. *¿Qué es burn rate?* `error_rate/(1-SLO)`; alertas multi-ventana en vez de por error suelto.
37. *¿Qué haces si se agota el budget?* Change freeze, foco en fiabilidad, postmortems.
38. *¿Respuesta a incidentes?* Blameless: severidades, roles IC/Ops/Comms, runbook por alarma.

**Resiliencia / operación**
39. *¿Qué pasa si cae una AZ?* ALB/ECS en la otra AZ; RDS failover; NAT por AZ.
40. *¿Cómo se auto-recupera un contenedor?* Health check falla → ALB lo drena → ECS lo reemplaza.
41. *¿Zero-downtime deploy?* Rolling (min 100/max 200) + circuit breaker.
42. *¿Cómo reduces toil?* IaC, ingesta y escalado automáticos, alarmas, self-healing.

**Troubleshooting (casos reales)**
43. *El deploy hace rollback en ComputeStack/Service, contenedor exit 1.* El no-root
    no podía leer `main.py` → `chmod 0644` en el Dockerfile.
44. *Rollback en ObservabilityStack por una alarma.* Metric-math con `Namespace` a nivel
    superior → quitarlo.
45. *El backfill “falla” pero hay datos.* El CLI corta a 60 s; el Lambda termina
    server-side (~90 s) → `--cli-read-timeout 180`; además es idempotente.
46. *`infra all` no corre backfill/verify.* Una línea `[[...]] && note` al final de una
    función retornaba 1 con `set -e` → usar `if..fi`.

**Escalabilidad / futuro**
47. *¿Cómo escalas si crece 100×?* Read replica, cache ElastiCache, particionar por
    tiempo, subir clase de RDS/Fargate.
48. *¿DR multi-región?* Read replica cross-region + Route53 failover; snapshots regionales.
49. *¿CI/CD?* CodeBuild ya construye; envolver `bootstrap→build→infra` en CodePipeline con
    aprobación manual antes de prod.
50. *¿Qué mejorarías?* Automatizar el DNS cross-account (delegación NS), rotación de
    secretos, WAF en el ALB, y tests de integración post-deploy.

---

## 17. Glosario rápido
- **AZ:** Availability Zone (datacenter aislado dentro de una región).
- **ENI:** Elastic Network Interface (tarjeta de red virtual).
- **UPSERT:** insert-or-update (`ON CONFLICT DO UPDATE`).
- **SLI/SLO:** indicador/objetivo de nivel de servicio.
- **Error budget:** margen de “mal” permitido por el SLO.
- **Burn rate:** velocidad de consumo del error budget.
- **SCP:** Service Control Policy (guardrail de AWS Organizations que deniega).
- **DLQ:** Dead-Letter Queue.
- **Circuit breaker (ECS):** revierte despliegues que no estabilizan.
- **Managed vs external DNS:** cert+DNS en la misma cuenta vs cross-account manual.
