# AWS-Nordvik – hyresgästportal på AWS

[![CI](https://github.com/adrianahlborg404-png/AWS-Nordvik/actions/workflows/ci.yml/badge.svg)](https://github.com/adrianahlborg404-png/AWS-Nordvik/actions/workflows/ci.yml)

Slutuppgift (uppgift 8, v49) i kursen Amazon Web Services, Moln- och virtualiseringsspecialist, Campus Mölndal.
**Adrian Ahlborg**

Nordvik Fastigheter AB förvaltar bostäder och lokaler och ska driftsätta en hyresgästportal (WordPress) på AWS. Den här lösningen provisionerar hela miljön som kod med CloudFormation. Portalen ska vara skalbar, robust och säker, och övervakas centralt. All data ligger i Sverige (`eu-north-1`). Nordvik Fastigheter AB är ett fiktivt bolag i uppgiften.

**Dokumentation (PDF):** [`docs/AWS-Uppgift8-v49-Adrian-Ahlborg.pdf`](docs/AWS-Uppgift8-v49-Adrian-Ahlborg.pdf)

![Hyresgästportalen](docs/portal.png)

## Resultat

Uppmätt mot den riktiga miljön 6 december 2026. Utskrifterna finns i [`docs/resultat/`](docs/resultat).

| Test | Resultat |
|---|---|
| [`verify.sh`](docs/resultat/verify.txt) | **73 av 73** kontroller OK: IaC utan drift, 20 IAM-fall i policy simulator, nätverk, data och backup, skalning, monitorering, data i Sverige |
| [`last.sh`](docs/resultat/last.txt), 120 samtidiga besökare | Utskalning 2 → 3 servrar på cirka 2 minuter, CPU från 77 % till 48 %. 20 200 av 20 206 sidvisningar lyckades, median 0,20 s. CPU-larmet gick efter 5 min över 70 % och blev OK igen |
| [`fel.sh`](docs/resultat/fel.txt), en server kraschar | Ur load balancern efter 21 s, ersättare frisk efter 157 s, 85 av 87 anrop lyckades |
| [`zon.sh`](docs/resultat/zon.txt), en zon faller bort | Databasen bytte zon på 30 s (RDS händelselogg), portalen borta cirka 8 s. Servrarna flyttade till den andra zonen på 25 s |
| [`backup.sh`](docs/resultat/backup.txt) | Dumpen läst in i en testdatabas: 12/12 tabeller, 7/7 inlägg, 6/6 filer. Servern nekas radera backupen |
| [`andring.sh`](docs/resultat/andring.txt) | Bytet till kontorsnätet ändrar 3 resurser på plats, ingen ersätts |
| Kostnad (AWS Pricing Calculator) | Cirka **93 USD** en vanlig månad, **113,94 USD** en månad med fullt månadsskifte. Tak 120 USD |

## Kraven och hur de möts

| Nordviks krav | Lösning |
|---|---|
| 10–20 besökare dagtid, upp mot 120 vid månadsskiftet. En `t3.micro` klarar ~30 vid 70 % CPU | Auto Scaling 2–6 servrar, target tracking på 50 % CPU och schemalagd skalning: minst 4 servrar den 25:e–2:a |
| Ska svara även om en server eller en hel zon faller bort | ALB och servrar i två zoner, RDS **Multi-AZ** och EFS i båda zonerna |
| Databas 2 GB (+100 MB/mån), filer 20 GB (+500 MB/mån) | RDS MariaDB 20 GB `gp3`, EFS för uppladdade filer, med IA-lagring efter 30 dagar |
| Backup 30 dagar, utanför servrarna | Nattlig databasdump och filspegel i S3 med versionering och livscykel 30 dagar. Dessutom RDS egna backuper: 30 dagar på ett betalt konto, 1 dag på AWS Free plan (se nedan) |
| Servrarna läser och skriver backup men raderar inte, inga nycklar på servrarna | Serverroll via instance profile. Uttryckligt *Deny* på radering i både rollen och bucket policyn. Bara via VPC:ts S3-endpoint |
| IT-drift (3 personer) administrerar, extern konsult får bara läsa | Grupper som bara får ta en roll: `nordvik-drift-admin` (MFA och admin-nätet) och `nordvik-konsult-read` (MFA, ViewOnly, nekas data) |
| Databasen aldrig nåbar från internet | Datasubnät utan route ut, NACL per lager, `PubliclyAccessible: false`, `db-sg` bara från `web-sg` |
| Admin bara från kontorsnätet 198.51.100.0/24 | `/wp-admin` spärras i load balancern för alla andra. Ingen SSH, servrarna nås via SSM. Bytet till kontorsnätet görs med [`andring.sh`](scripts/andring.sh) |
| Larm vid CPU > 70 % i 5 min, minne > 80 %, disk > 80 % | CloudWatch-agent, 9 larm till driftmejlet, dashboard och canary |
| Högst 120 USD/mån, budget med larm | AWS Budget i koden (80 %, prognos 100 % och 100 %) och en kostnadsberäkning |
| All data i Sverige | Allt i `eu-north-1`. Rollerna nekas andra regioner |

## Arkitektur

![Arkitektur](docs/arkitektur.png)

Fem stackar i Stockholm som bygger på varandra via exports, plus budgeten:

```
natverk -> data -> iam -> webb -> overvakning        (eu-north-1)
budget                                               (us-east-1, AWS Budgets är globalt)
```

| Stack | Innehåll |
|---|---|
| [`natverk.yaml`](cloudformation/natverk.yaml) | VPC `10.20.0.0/16`, sex subnät (ALB, webb och data i två zoner), en NACL per lager, security groups i kedja, S3 gateway endpoint, VPC Flow Logs |
| [`data.yaml`](cloudformation/data.yaml) | RDS MariaDB Multi-AZ, EFS, Secrets Manager (DB-lösenord och WordPress-nycklar), S3-backup med versionering, livscykel och bucket policy |
| [`iam.yaml`](cloudformation/iam.yaml) | Serverroll, driftroll, konsultroll, grupper, användare (utan inloggningsuppgifter) och regionspärr |
| [`webb.yaml`](cloudformation/webb.yaml) | Launch template (WordPress via user data), ALB med admin-spärr, Auto Scaling 2–6 med target tracking och schemalagd skalning |
| [`overvakning.yaml`](cloudformation/overvakning.yaml) | CloudWatch-agent via SSM, loggrupper, metric filters, 9 larm, SNS till e-post, dashboard, Logs Insights-frågor och Lambda-canary |
| [`budget.yaml`](cloudformation/budget.yaml) | Månadsbudget 120 USD med e-postlarm. Ligger i `us-east-1` eftersom CloudFormation-typen för AWS Budgets inte finns i Stockholm. Den innehåller ingen kunddata. |

Portalens innehåll (sidor och nyheter) ligger som filer i [`wordpress/`](wordpress) och läggs in med WP-CLI av [`innehall.sh`](scripts/innehall.sh), också det via SSM.

Alla värden som skiljer en miljö från en annan finns i [`parametrar/nordvik.env`](parametrar/nordvik.env).

### Defense in depth

![Defense in depth](docs/forsvar.png)

### IAM

![IAM](docs/iam.png)

## Köra

I AWS CloudShell, region Stockholm:

```bash
git clone https://github.com/adrianahlborg404-png/AWS-Nordvik.git
cd AWS-Nordvik/scripts

# Bara på ett konto med AWS Free plan (se nedan):
echo RDS_BACKUP_DAGAR=1 > ../parametrar/lokal.env

bash deploy.sh <DIN-IP>    # hela miljön, 25-35 min. Bekräfta mejlet från AWS Notifications.
bash innehall.sh           # portalens sidor och nyheter, från wordpress/ i repot
bash verify.sh             # verifierar alla delmoment
bash last.sh               # 120 simulerade besökare, visar utskalning
bash fel.sh                # en server kraschar medan portalen anropas
bash zon.sh                # en zon faller bort och databasen byter zon
bash backup.sh             # backup, återläsning och nekad radering
bash loggar.sh             # sparade Logs Insights-frågor
bash andring.sh            # visar bytet av admin-nätet till kontorsnätet
bash teardown.sh           # river allt
```

## Avgränsningar

- **Webbservrarna ligger i publika subnät utan NAT gateway.** De tar bara emot trafik från load balancern (NACL och security group) och har inga admin-portar. Privata subnät med NAT gateway är säkrare: servrarna får ingen publik adress alls. Det kostar cirka 33 USD/mån per zon, och med en per zon blir driften cirka 160–180 USD/mån, över budgeten på 120 USD. Rekommendationen är att höja budgeten och byta. Se dokumentationen, avsnitt 8.
- **HTTP utan certifikat**, eftersom det inte finns någon domän. I drift: Route 53 och ACM-certifikat på load balancern, och HTTP omdirigeras till HTTPS.
- **IAM-användarna skapas utan lösenord och nycklar.** Inloggning och MFA sätts upp av IT-drift när en person börjar.
- WordPress driftsätts som det är. Tyngdpunkten ligger på infrastrukturen runt portalen.

## AWS Free plan – behövs en uppgraderad kontoplan?

**Vad som hände:** Första körningen av `deploy.sh` stoppade i datastacken med felet *"The specified backup retention period exceeds the maximum available to free tier customers"*. Kontot som miljön byggdes i ligger på AWS Free plan, och där tillåter RDS bara 1 dags automatisk backup. Mallen bad om 30.

**Lösningen:** Värdet ändras utan att röra koden i git. Skripten läser [`parametrar/nordvik.env`](parametrar/nordvik.env) och därefter `parametrar/lokal.env` om den finns. Den filen finns bara i CloudShell och är undantagen i `.gitignore`:

```bash
echo RDS_BACKUP_DAGAR=1 > ../parametrar/lokal.env
bash deploy.sh <DIN-IP>
```

`deploy.sh` tar själv bort en datastack som misslyckades första gången (`ROLLBACK_COMPLETE`) innan den försöker igen. `verify.sh` läser samma fil och förväntar sig då 1 dag.

**Kravet på 30 dagars backup klaras ändå.** Kravet gäller backup *utanför servrarna*, och det är databasdumpen som servrarna lägger i S3 varje natt (`db/`, livscykel 30 dagar) som uppfyller det. RDS egna automatiska backuper är ett extra lager för snabb återställning till en viss tidpunkt. Med 1 dag går det bara att återställa till en tidpunkt det senaste dygnet. Äldre än så återställs från S3-dumpen.

**Behövs en uppgraderad plan?**

| | Behövs Paid plan? | Varför |
|---|---|---|
| Den här labbmiljön (kursen) | **Nej** | Med `lokal.env` byggs hela miljön och alla krav i uppgiften kan verifieras. Miljön rivs efteråt med `teardown.sh`. |
| Nordvik i drift | **Ja** | En Free plan upphör efter 6 månader eller när krediterna är slut, och den begränsar tjänster som RDS. En produktionsportal kan inte ligga på ett konto som stängs av eller begränsas. Med Paid plan sätts RDS-backupen tillbaka till 30 dagar (ta bort `lokal.env`). |

Att byta till Paid plan kostar inget i sig. Krediterna finns kvar och dras först, sedan debiteras vanliga priser. Kostnadsberäkningen (cirka 93 USD en vanlig månad, 113,94 USD vid fullt månadsskifte) bygger redan på vanliga priser för ett betalt konto, så budgeten på 120 USD gäller oförändrad.

Om Free plan även hade stoppat RDS Multi-AZ hade samma fil använts (`DB_MULTI_AZ=false`). Då klarar databasen inte ett zonbortfall i labbmiljön, men gör det i drift på ett betalt konto.

## Fel under bygget och hur de löstes

| Fel | Orsak | Lösning |
|---|---|---|
| `cfn-lint E3006`, sedan *"Unrecognized resource types: AWS::Budgets::Budget"* | CloudFormation-typen för AWS Budgets finns inte i Stockholm | Budgeten flyttades till en egen stack, [`budget.yaml`](cloudformation/budget.yaml), i `us-east-1`. Den innehåller ingen kunddata. |
| RDS: *"backup retention period exceeds the maximum available to free tier customers"* | Kontot ligger på AWS Free plan | `parametrar/lokal.env` med `RDS_BACKUP_DAGAR=1`, se avsnittet om AWS Free plan ovan |
| CloudShell kopplades ifrån mitt i bygget | Sessionen stängdes medan RDS byggdes | CloudFormation byggde vidare på AWS sida. `deploy.sh` väntar nu ut en stack som redan bygger, så skriptet kan köras om när som helst. |
| `verify.sh`: konsultrollen fick `explicitDeny` på läsning | Testet skickade inte med regionen till IAM-simulatorn, så regionspärren slog till. Rollen var rätt, testet var fel. | Testet skickar `aws:RequestedRegion=eu-north-1`, som det redan gjorde för driftrollen |
| `verify.sh`: key pair blev tomt i stället för `None` | AWS utelämnar fältet när servern saknar nyckel | Tomt räknas som ingen nyckel |
| `verify.sh`: livscykeln blev `None/None` | S3 lagrar prefixet i ett annat fält än testet läste | Reglerna slås upp på sina ID:n |
| `zon.sh` slog ut zon a medan databasens primär låg i zon b, så failovern flyttade databasen *in i* zonen som skulle vara borta | Testet valde alltid zon a | Testet slår nu ut zonen där databasens primär ligger, vilket är det värsta fallet, och väntar tills RDS rapporterar den nya zonen. Det skriver också ut RDS egen händelselogg. |
| `zon.sh` såg aldrig databasen byta zon | RDS-fältet `AvailabilityZone` uppdateras först lång tid efter en failover | Testet läser i stället vilken zon databasens endpoint pekar på via DNS och nätverkskortet. Endpointen pekar alltid på den aktiva primären. |
| `backup.sh` visade livscykelns prefix som `None` och kontonumret i felmeddelandet | Samma prefixfält som ovan. AWS skriver ut kontonumret i `AccessDenied`. | Prefixet läses från `Filter.Prefix`, och kontonumret maskas i utskriften. Återläsningen gjordes samtidigt om från en gzip-kontroll till en riktig inläsning i en tillfällig databas. |
| Sidan Nyheter saknades i portalen | WP-CLI skapar inte en sida från en tom fil, och felet syntes inte inne i `$(…)` | Egen fil för sidan och `shopt -s inherit_errexit` i [`wordpress/innehall.sh`](wordpress/innehall.sh) |

## Cloud native – nästa steg för Nordvik

Databas, filer, backup, larm och canary är redan hanterade tjänster, och servrarna sköts utan SSH. Det som återstår är WordPress-servrarna. I ordning:

1. **HTTPS** med ACM-certifikat och Route 53 (ryms i budgeten).
2. **AWS Backup** för RDS och EFS med 30 dagars lagring i stället för egna nattjobb.
3. **ECS på Fargate**: WordPress som container-image, inga servrar att patcha. Kombineras med privata subnät.
4. **CloudFront och AWS WAF**: cache nära besökaren och skydd mot vanliga attacker mot WordPress.
5. **Aurora Serverless v2** utvärderas om lasten varierar mer.

## CI

GitHub Actions kör `bash -n`, ShellCheck och cfn-lint på varje push.
