

# VSCode Extensions
* Docker
* rust-analyzer
* ShellCheck (by Timon Wong)
* macros (by geddski)
* YAML (by Red Hat)
* vscode-k8s-quick-attach (by mtsmfm)
    You can do this through k9s
* Python
* Jupyter
* C/C++
* C/C++ Extension Pack
* GitHub Copilot
* GitHub Copilot Chat

   
### Why we need to use a relative import in the generated protoc files when using Python scripts rather than packages:
https://stackoverflow.com/questions/4383571/importing-files-from-different-folder
https://stackoverflow.com/questions/16004076/python-importing-a-module-that-imports-a-module?rq=3
https://stackoverflow.com/questions/43476403/importerror-no-module-named-something
https://stackoverflow.com/questions/10533679/python-import-a-module-from-a-directory-thats-not-a-package
https://stackoverflow.com/questions/16004076/python-importing-a-module-that-imports-a-module

# TODO:
- Remove mr.code from workspace name to make this dotfile generic
- Fix PATH so that when you enter python it works
- Update kind-config.yaml to have all the bells and whistles including subnet, new version of k8s, mount to local path, and script to update local path using sed
- When using rust, locally, make sure debugging works
- when using rust in a container, make sure debugging works
- Get kagent running
- Call install files from configure-mac.sh; first make sure they match what is already being called in configure-mac.sh
- rust map reduce implementation
- argo cd
- argo workflows
- argo events