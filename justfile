playbook_path := "./"
user := "tf2server"
forks := "20"
inventory := "prod.hosts"

all: site

update-ansible:
    nix flake update && nix flake archive
    ansible-galaxy collection install -r requirements.yml --upgrade

lint:
    @ansible-lint --exclude sm_plugins --exclude watcher --exclude roles/*/files

deps:
    @ansible-galaxy collection install -r requirements.yml

# Compile sourcemod plugins under roles/sourcemod, outputting .smx artifacts
# into roles/sourcemod/files/addons/sourcemod/plugins. No argument compiles
# all top-level plugins; a plugin name compiles just that one.
# Usage: just spcompile [PluginName]
# Example: just spcompile EdictLimiter
spcompile name="":
    @scripts/compile-sp-plugin.sh "{{ name }}"

adduser:
    @ansible-playbook -u root -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/adduser.yml

srcds:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/srcds.yml

web:
    ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/web.yml --limit metrics

# Apply only the metrics role (prometheus + grafana), skipping caddy and gbans.
metrics:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} --tags metrics-server {{ playbook_path }}/web.yml

# vpn:
#     @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/vpn.yml
# Note: vpn.yml does not exist. Remove or implement the vpn playbook.

system:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/system.yml

tune:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/tune.yml

site:
    ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} site.yml

update:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/update.yml

game_engine:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} --tags game_engine {{ playbook_path }}/srcds.yml

game_config:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} --tags game_config {{ playbook_path }}/srcds.yml

a2scache:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/a2scache.yml

a2scache_config:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} --tags game_config {{ playbook_path }}/a2scache.yml

demostats:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/demostats.yml

tf2bdd:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/tf2bdd.yml

firewall:
    @ansible-playbook -u {{ user }} -i {{ inventory }} --forks {{ forks }} {{ playbook_path }}/firewall.yml
