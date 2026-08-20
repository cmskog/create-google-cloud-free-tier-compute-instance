{
  coreutils,
  gnused,
  google-cloud-sdk,
  lib,
  nixos-rebuild,
  util-linux,
  writeShellScriptBin,
  writeTextFile
}
:
writeShellScriptBin
  "create-google-cloud-free-tier-compute-instance"
  ''
  PATH=${coreutils}/bin
  set \
    -o errexit \
    -o nounset \
    -o pipefail
  shopt -s shift_verbose

  ACTIVE_GOOGLE_ACCOUNT="$( ${google-cloud-sdk}/bin/gcloud auth list --filter=status:ACTIVE --format="value(account)" )"
  if [[ "$ACTIVE_GOOGLE_ACCOUNT" ]]
  then
    echo "Active Google Cloud account: '$ACTIVE_GOOGLE_ACCOUNT'"
  else
    echo "No active Google Cloud account"
    exit 1
  fi

  GOOGLE_CLOUD_PROJECT_ID="$( ${google-cloud-sdk}/bin/gcloud config get core/project 2>/dev/null )"
  if [[ "$GOOGLE_CLOUD_PROJECT_ID" ]]
  then
    echo "Google Cloud project id = $GOOGLE_CLOUD_PROJECT_ID"
  else
    echo "No Google Cloud project id set"
    exit 2
  fi

  GCEDIR="$(mktemp --tmpdir -d GCEXXX)"

  (cd "$GCEDIR" \
    && ${lib.getExe nixos-rebuild} \
         build-image \
         --image-variant google-compute \
         -I nixos-config='${ writeTextFile
                               {
                                 name = "google-compute-configuration";
                                 text =
                                   ''
                                     {
                                       lib,
                                       ...
                                     }:
                                     {
                                       security.googleOsLogin.enable = lib.mkForce false;
                                       systemd.services.google-guest-agent.enable = lib.mkForce false;

                                       users.users.test =
                                       {
                                         createHome = true;
                                         home = "/home/test";
                                         group = "users";
                                         extraGroups = [ "wheel" ];
                                         isNormalUser = true;
                                         useDefaultShell = true;
                                         openssh.authorizedKeys.keys =
                                         [
                                           "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMfROAh6Dlzn5Yr7K6MLVN4Ojf+F/hIFSYC1Qqatfrc/ foobar"
                                         ];
                                       };

                                       system.stateVersion = "26.05";
                                     }
                                   '';
                               }
                          }'
  )

  readonly IMGDIR="''${GCEDIR}/result"

  readonly IMGPATH="$(echo "$IMGDIR"/*.tar.gz)"
  echo "$IMGPATH"
  if [[ -f "$IMGPATH" ]]
  then
    echo "Image tar file is in path '$IMGPATH'"
  else
    echo "Image '$IMGPATH' does not exist"
    exit 3
  fi

  readonly -a FREE_TIER_REGIONS=( us-west1 us-central1 us-east1 )
  readonly -a FREE_TIER_ZONES=( $( ${google-cloud-sdk}/bin/gcloud compute zones list --format='value(name)' --filter="region=( ''${FREE_TIER_REGIONS[*]} )" ) )
  if (( ''${#FREE_TIER_ZONES[@]} ))
  then
    echo "''${#FREE_TIER_ZONES[@]} zones for Free Tier Google Cloud Compute"
  else
    echo "No zones in Google Cloud Compute !?!"
    exit 1
  fi

  readonly TARGET_REGION=''${FREE_TIER_REGIONS[ $(( $SRANDOM % ''${#FREE_TIER_REGIONS[@]} )) ]}
  echo "TARGET_REGION = $TARGET_REGION"
  readonly -a TARGET_ZONES=( $( ${google-cloud-sdk}/bin/gcloud compute zones list --format='value(name)' --filter="region=( $TARGET_REGION )" ) )
  if (( ''${#TARGET_ZONES[@]} ))
  then
    echo "''${#TARGET_ZONES[@]} zones for target region '$TARGET_REGION'"
  else
    echo "No zones for target region '$TARGET_REGION' !?!"
    exit 2
  fi
  readonly TARGET_ZONE=''${TARGET_ZONES[ $(( $SRANDOM % ''${#TARGET_ZONES[@]} )) ]}
  echo "TARGET_ZONE = $TARGET_ZONE"

  readonly BUCKET_NAME="b$(${util-linux.bin}/bin/uuidgen -r)"
  readonly BUCKET_LOCATION=$TARGET_REGION
  readonly BUCKET_DEFAULT_STORAGE_CLASS=Standard
  echo "Bucket region is $BUCKET_LOCATION"
  echo "Bucket default storage class is $BUCKET_DEFAULT_STORAGE_CLASS"

  echo "Creating bucket '$BUCKET_NAME' in location '$BUCKET_LOCATION'..."
  ${google-cloud-sdk}/bin/gcloud storage buckets create "gs://$BUCKET_NAME" --default-storage-class="$BUCKET_DEFAULT_STORAGE_CLASS" --location=$BUCKET_LOCATION

  ${google-cloud-sdk}/bin/gcloud storage buckets describe "gs://$BUCKET_NAME"

  readonly DISK_IMAGE="di$(${util-linux.bin}/bin/uuidgen -r).tar.gz"
  echo "DISK_IMAGE = $DISK_IMAGE"

  if ${google-cloud-sdk}/bin/gsutil ls "gs://''${BUCKET_NAME}/$DISK_IMAGE"
  then
    echo "Bucket '$BUCKET_NAME' already has a file named '$DISK_IMAGE'"
  else
    ${google-cloud-sdk}/bin/gsutil cp "$IMGPATH" "gs://''${BUCKET_NAME}/$DISK_IMAGE"

    readonly COMPUTE_IMAGE="ci$(${util-linux.bin}/bin/uuidgen -r)"
    echo "Creating compute image $COMPUTE_IMAGE..."
    ${google-cloud-sdk}/bin/gcloud compute images create \
      "$COMPUTE_IMAGE" \
      --source-uri "gs://''${BUCKET_NAME}/$DISK_IMAGE"

    echo "Removing disk image '$DISK_IMAGE' from bucket '$BUCKET_NAME'..."
    ${google-cloud-sdk}/bin/gsutil -q rm "gs://''${BUCKET_NAME}/$DISK_IMAGE"

    ${google-cloud-sdk}/bin/gcloud compute images list --no-standard-images

    readonly INSTANCE_NAME="i$(${util-linux.bin}/bin/uuidgen -r)"
    echo "Creating instance '$INSTANCE_NAME'..."
    ${google-cloud-sdk}/bin/gcloud compute instances create \
      "$INSTANCE_NAME" \
      --zone="$TARGET_ZONE" \
      --machine-type=e2-micro \
      --network-interface=network-tier=STANDARD,stack-type=IPV4_ONLY,subnet=default \
      --create-disk=auto-delete=yes,boot=yes,device-name="$INSTANCE_NAME",image="$COMPUTE_IMAGE",mode=rw,size=30,type=pd-standard
    ${google-cloud-sdk}/bin/gcloud compute instances describe --zone="$TARGET_ZONE" "$INSTANCE_NAME"

    echo "Deleting compute image '$COMPUTE_IMAGE'"
    ${google-cloud-sdk}/bin/gcloud -q compute images delete "$COMPUTE_IMAGE"

    ${google-cloud-sdk}/bin/gcloud compute images list --no-standard-images
  fi

  echo "Deleting bucket '$BUCKET_NAME'..."
  ${google-cloud-sdk}/bin/gcloud -q storage buckets delete "gs://$BUCKET_NAME"
  ''
