# Link dedicado Sunshine → Moonlight com o Sagemcom

Passo a passo para tirar o stream do Wi-Fi da Telenor e colocá-lo numa rede só
dele: o Sagemcom F@st 3890V3 fica ao lado do PC host, ligado por cabo, e o HTPC
se conecta a ele pelo Wi-Fi de 5 GHz, num canal fixo.

## Por quê

O Moonlight avisava de conexão lenta mesmo com o bitrate baixo. O que foi
medido em 21/12/2026:

- **O stream passava duas vezes pelo ar:** host → roteador da Telenor → HTPC,
  no mesmo canal.
- **O trecho do host é ruim.** O sinal atravessa a parede da cozinha, o
  micro-ondas, a geladeira, o freezer, uma esquina e uma parede de concreto.
  O host chegava ao roteador com -66 dBm.
- **O canal é disputado.** O 5 GHz da Telenor tinha 10 aparelhos, entre eles
  dois iRobots em modo antigo e iPhones longe do roteador. O ping até o
  roteador tinha média de 2 ms, mas picos de 32 ms.
- **O canal muda sozinho.** O roteador da Telenor (i4882) usa seleção
  automática com DFS (canal 100) e "auto clean channel" ligado. A Telenor
  bloqueia essas opções: não dá para fixar o canal pelo painel.

Com o novo esquema, o stream passa pelo ar uma vez só, sem paredes, num canal
fixo usado só pelos dois PCs.

## Como fica

```
Telenor ◄─Wi-Fi─ HOST 192.168.0.2 ─cabo─ Sagemcom ─Wi-Fi ch48─ HTPC 192.168.0.10
           (internet)  (repassa a internet)                     (gateway = host)
```

| Aparelho | Endereço | Papel |
| --- | --- | --- |
| Sagemcom | `192.168.0.1` | Ponto de acesso, sem internet própria |
| PC host | `192.168.0.2` (cabo) | Sunshine, e repassa a internet do Wi-Fi para o HTPC |
| HTPC | `192.168.0.10` (Wi-Fi) | Moonlight, usa o host como gateway |

## 0. Sagemcom (feito em 21/12/2026)

Painel em `http://192.168.0.1/2.0/gui/`. A sessão expira rápido, então talvez
seja preciso entrar de novo.

| Onde | Valor |
| --- | --- |
| Wi-Fi → Basic → 5 GHz → Channel | 48 (5240 MHz) |
| Wi-Fi → Advanced → 5 GHz → Bandwidth | 80 MHz |
| Wi-Fi → Basic → 2.4 GHz → Enable SSID | OFF |
| Wi-Fi → Band steering | OFF |
| Gateway Settings → LAN & DHCP | Faixa `192.168.0.100–199`, concessão de 1 dia |

O canal 48 fica fora do DFS e longe do canal 100 da Telenor, e o bloco 36 a 48
tem só um vizinho fraco. A faixa de DHCP deixa livres os endereços fixos `.2` e
`.10`. O nome e a senha da rede ("Outer Heaven 5G") não mudaram.

## 1. PC host: rodar o script

Copie `sagemcom-host.sh` para o host e rode:

```sh
sudo ./sagemcom-host.sh
```

Na primeira linha da saída, confira se `Cabo:` e `Wi-Fi:` mostram as placas
certas. Se não mostrarem, indique-as: `sudo ./sagemcom-host.sh --eth enp5s0
--wifi wlp6s0`.

O script:

1. cria o perfil `sagemcom` no cabo, com IP fixo `192.168.0.2`, sem rota
   padrão (a internet continua pelo Wi-Fi) e na zona `trusted` do firewall,
   para o Sunshine aceitar o HTPC;
2. liga o encaminhamento IPv4 e o mantém depois de reiniciar;
3. cria a política `htpc-out` do firewalld, que faz o NAT do cabo para o
   Wi-Fi.

Pode rodar de novo sem problema. Para desfazer tudo: `sudo ./sagemcom-host.sh
--undo`.

## 2. Mudar o Sagemcom de lugar

1. Tire o cabo que liga o Sagemcom ao HTPC.
2. Coloque o Sagemcom perto do host e ligue um cabo entre uma porta LAN dele e
   o host.
3. No host, rode `nmcli con up sagemcom`.
4. No host, rode `ping -c 5 192.168.0.1`. Se responder, essa parte está pronta.

## 3. HTPC: conectar ao Sagemcom

Faça os passos 1 e 2 antes deste. Se o HTPC trocar de rede sem o host pronto,
fica sem internet.

1. No menu de Wi-Fi do GNOME, conecte ao "Outer Heaven 5G" e digite a senha.
2. Ajuste o perfil, ou peça ao Claude para fazer isso:

   ```sh
   nmcli con modify "Outer Heaven 5G" \
       ipv4.method manual ipv4.addresses 192.168.0.10/24 \
       ipv4.gateway 192.168.0.2 ipv4.dns 1.1.1.1 \
       connection.autoconnect-priority 10
   nmcli con up "Outer Heaven 5G"
   ```

   A rede `TN-UZ7383` continua salva, com prioridade 0, como reserva.
3. Confira se a senha ficou salva para a máquina toda, e não só no chaveiro do
   seu usuário:

   ```sh
   nmcli -g 802-11-wireless-security.psk-flags con show "Outer Heaven 5G"
   ```

   `0` está certo. Se aparecer `1`, a senha está no chaveiro e o HTPC só
   conecta depois do login. Nesse caso, rode
   `sudo nmcli con modify "Outer Heaven 5G" 802-11-wireless-security.psk-flags 0`
   e depois `nmcli --ask con up "Outer Heaven 5G"`, digitando a senha de novo
   quando ela for pedida.
4. Teste:

   ```sh
   iw dev wlo1 link                        # sinal e taxa até o Sagemcom
   ping -c 200 -i 0.05 -q 192.168.0.2      # atraso e jitter até o host
   ping -c 5 1.1.1.1                       # internet através do host
   ```

## 4. Moonlight

1. Adicione o host manualmente pelo IP `192.168.0.2`. Talvez seja preciso
   parear de novo com o PIN do Sunshine.
2. Teste com o bitrate que você usava antes de reduzir.

## 5. Internet do HTPC com o host desligado

No Sagemcom, o HTPC só tem internet com o host ligado. Há duas saídas:

- **Adaptador Wi-Fi USB no HTPC** (recomendado; de chip MediaTek, por exemplo,
  que funciona no Fedora sem driver extra). O Wi-Fi interno fica só com o
  Sagemcom e o adaptador fica na Telenor, de preferência no 2,4 GHz. Assim o
  host não precisa mais repassar a internet, e a etapa de NAT do script fica
  sobrando.
- **Sem comprar nada: `wifi-failover.sh`** (feito em 21/12/2026). É um serviço
  que muda o Wi-Fi do HTPC sozinho:
  - no Sagemcom, testa o host (`192.168.0.2`) a cada 5 s. Depois de 3 falhas
    seguidas, troca para a `TN-UZ7383`;
  - na Telenor, procura o host pela rede da Telenor como `outerheaven.local`
    (o Wi-Fi do host também está nela) e, quando ele responde, volta para o
    Sagemcom;
  - se o Sagemcom falhar de novo menos de 5 min depois de voltar, a próxima
    tentativa espera o dobro (60 s, 120 s... até 30 min), para não ficar
    trocando sem parar;
  - se o próprio Sagemcom sumir, o NetworkManager já cai para a Telenor
    sozinho, porque os dois perfis conectam automaticamente e o Sagemcom tem
    prioridade 10.

  Instalar (uma vez): `sudo ./wifi-failover.sh --install`. Acompanhar:
  `journalctl -fu wifi-failover` ou `./wifi-failover.sh --status`. Remover:
  `sudo ./wifi-failover.sh --uninstall`.

  Trocar na mão, sem sudo:

  | Comando | O que faz |
  | --- | --- |
  | `wifi-failover.sh --sagemcom` | Muda para o "Outer Heaven 5G" e avisa se o host não responder |
  | `wifi-failover.sh --telenor` | Muda para a `TN-UZ7383` |

  O serviço continua valendo depois de uma troca manual. Com o host desligado,
  ele volta para a Telenor em uns 15 s. Com o host ligado, sai da Telenor e
  volta para o Sagemcom na verificação seguinte.

## Configurações por máquina ou por usuário

| O quê | Escopo |
| --- | --- |
| Perfis do NetworkManager, encaminhamento IPv4, firewall | Máquina (valem desde o boot, antes do login) |
| Senha do Wi-Fi | Máquina se `psk-flags` for `0`; só do usuário se for `1` |
| Sagemcom e Telenor | O próprio roteador |
| Moonlight | Usuário (`~/.config/Moonlight Game Streaming Project/`) |
| Sunshine | Usuário que roda o serviço (`~/.config/sunshine/`) |

## Outras opções que foram consideradas

- **Fixar o canal da Telenor:** bloqueado no painel. Dá para pedir ao suporte
  canal fixo em 100 e "auto clean channel" em `nightly-non-disruptive`. Isso
  melhora a rede da casa toda, mas não resolve as paredes.
- **Sagemcom ao lado da Telenor, por cabo:** funciona (com o DHCP desligado e
  um IP fixo na rede `192.168.1.x`) e dá internet direto aos dois PCs. Mas o
  stream continua passando duas vezes pelo ar e atravessando as mesmas paredes,
  os canais 36 a 48 transmitem com menos potência, e o Wi-Fi da Telenor não
  pode ser desligado.
- **Sagemcom como repetidor da Telenor:** o firmware não tem modo cliente. A
  aba "Wi-Fi Mesh" é para os extensores da própria operadora.
- **A solução definitiva:** um cabo da Telenor até o host (um cabo de rede chato
  rente ao rodapé, ou adaptadores powerline).

## Se der errado

| Sintoma | O que verificar |
| --- | --- |
| Host não pinga `192.168.0.1` | `nmcli con show --active` mostra `sagemcom`? Se outro perfil estiver ativo no cabo, rode `nmcli con up sagemcom` |
| HTPC conecta, mas fica sem internet | No host, rode `sysctl net.ipv4.ip_forward` (deve ser 1) e `firewall-cmd --info-policy htpc-out` |
| Moonlight não encontra o host | Adicione pelo IP; no host, rode `firewall-cmd --get-zone-of-interface=<cabo>` (deve ser `trusted`) |
| Sagemcom voltou para o canal 108 ou o 2,4 GHz voltou | Uma mudança não foi salva: aplique uma de cada vez e confira a faixa "Data successfully saved" |
