# Intenta crear la máquina gratis de Oracle (ARM) para el servidor de Minecraft.
# Lo lanza una tarea programada de Windows cada 2 minutos hasta que lo consigue.
# Cuando la máquina existe, guarda su IP en ip-servidor.txt y no vuelve a hacer nada.
import base64, datetime, os, sys, time
import oci

DIR = os.path.dirname(os.path.abspath(__file__))
LOG = os.path.join(DIR, "crear-servidor.log")
IPFILE = os.path.join(DIR, "ip-servidor.txt")
NAME = "minecraft-server"
AD = "rXSw:EU-MADRID-1-AD-1"
SUBNET = "ocid1.subnet.oc1.eu-madrid-1.aaaaaaaalvslfby64spkck5vwwsc6mup6gb2p4hy6nwpgyyr2gmtyd2zg3sa"
IMAGE = "ocid1.image.oc1.eu-madrid-1.aaaaaaaatg2bca4ucqotj24bqm7olnocyvq7qrga3i4lhmnfn6nqfvpaoz5a"  # Ubuntu 26.04 aarch64
SSH_PUB = open(os.environ.get("SSH_PUB_FILE", os.path.expanduser("~/.ssh/minecraft_oracle.pub"))).read().strip()
# Primero el tamaño bueno; si no hay hueco, uno más pequeño (más fácil de conseguir)
SIZES = [(2, 12, "6G"), (1, 6, "4G")]


def log(m):
    print(m, flush=True)
    with open(LOG, "a", encoding="utf-8") as f:
        f.write(f"{datetime.datetime.now():%Y-%m-%d %H:%M:%S}  {m}\n")


def user_data(heap):
    script = open(os.path.join(DIR, "cloud-init.sh"), encoding="utf-8").read()
    script = script.replace("\nHEAP=6G", f"\nHEAP={heap}")
    return base64.b64encode(script.encode()).decode()


def clients():
    if os.environ.get("OCI_INSTANCE_PRINCIPAL"):
        # En la máquina mini de Oracle: se identifica con sus propios permisos, sin claves
        signer = oci.auth.signers.InstancePrincipalsSecurityTokenSigner()
        cfg = {"region": "eu-madrid-1"}
        return (signer.tenancy_id, oci.core.ComputeClient(cfg, signer=signer),
                oci.core.VirtualNetworkClient(cfg, signer=signer))
    if os.environ.get("OCI_KEY"):
        # En GitHub Actions: los datos vienen de los secretos del repositorio
        cfg = {"user": os.environ["OCI_USER"], "fingerprint": os.environ["OCI_FINGERPRINT"],
               "tenancy": os.environ["OCI_TENANCY"], "region": "eu-madrid-1",
               "key_content": os.environ["OCI_KEY"]}
    else:
        cfg = oci.config.from_file()
    return cfg["tenancy"], oci.core.ComputeClient(cfg), oci.core.VirtualNetworkClient(cfg)


def main():
    t, compute, net = clients()

    alive = [i for i in compute.list_instances(t, display_name=NAME).data
             if i.lifecycle_state not in ("TERMINATED", "TERMINATING")]
    if alive:
        inst = alive[0]
        for _ in range(30):
            vnics = compute.list_vnic_attachments(t, instance_id=inst.id).data
            if vnics:
                ip = net.get_vnic(vnics[0].vnic_id).data.public_ip
                if ip:
                    if not os.path.exists(IPFILE):
                        open(IPFILE, "w").write(ip)
                        log(f"MAQUINA LISTA. IP: {ip}")
                    return 0
            time.sleep(10)
        return 0

    if "--solo-comprobar" in sys.argv:
        return 1   # el PC solo mira si ya existe la máquina; los intentos los hace GitHub

    for ocpus, mem, heap in SIZES:
        try:
            compute.launch_instance(oci.core.models.LaunchInstanceDetails(
                availability_domain=AD, compartment_id=t, display_name=NAME,
                shape="VM.Standard.A1.Flex",
                shape_config=oci.core.models.LaunchInstanceShapeConfigDetails(ocpus=ocpus, memory_in_gbs=mem),
                source_details=oci.core.models.InstanceSourceViaImageDetails(image_id=IMAGE),
                create_vnic_details=oci.core.models.CreateVnicDetails(subnet_id=SUBNET, assign_public_ip=True),
                metadata={"ssh_authorized_keys": SSH_PUB, "user_data": user_data(heap)},
            ))
            log(f"CREADA con {ocpus} OCPU / {mem} GB. Esperando IP...")
            time.sleep(60)
            return main()
        except oci.exceptions.ServiceError as e:
            log(f"{ocpus} OCPU/{mem} GB: {e.status} {e.code} - {e.message[:90]}")
            if e.status == 429:
                return 1
            time.sleep(30)
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:
        log(f"Error: {e!r}"[:300])
        sys.exit(1)
