# Author workflows in Noko

Open **Workflows → Author** in the Mac app. Author uses the active local profile and runs the approved drafting executable directly. It needs no listener and never starts a workflow.

## Prepare a private project and drafting route

1. Choose a private editor root that contains the active profile's project. For example, for profile `default`, the folder you pick contains `default/sources` and `default/copies`. The root and its project directories must be private, owned by your account, and reachable without crossing symbolic links. The app uses the same project layout as `noko serve --editor-root`.
2. Use `noko provider add` or `noko provider update` to configure an instance and its allowed models in the selected local profile and the `local` actor namespace. Use `noko provider list` to see the revision, instance IDs, and allowed models. A supported built-in instance can use an explicitly configured route default. With a custom registration, the registered models are available for that instance. An unavailable or failed provider observation disables its choices.
3. Put the following lines in `~/.noko/nokoapp/workflow-authoring.conf`. Use mode `0600`, your own account as the file owner, and a final newline. Replace the profile, route, instance, and executable with your reviewed local values. The executable must have an absolute canonical path, support read-only access, and be writable only by its owner. Set `deadline-ms` from 1000 to 86399000.

   ```ini
   format=1
   profile=default
   actor=local
   agent=claude-code
   instance=local-drafter
   executable=/absolute/path/to/reviewed/claude
   access=read-only
   deadline-ms=600000
   ```

The registration contains provider metadata. The authoring file grants use of a specific local route and executable after session confirmation. It contains no credentials. The selection uses that exact instance, driver, and model. Changes to the profile, configuration, provider snapshot, or executable require a fresh review.

## Create a source

Choose the project, then **Allow project writes** for the displayed profile and project. Choose **New source**, enter a fresh source ID, and choose a model with **Next model** or **Previous model**. Review **Approve executable**, enter a **Description**, then select **Generate**. The confirmation shows the exact description and selection. Use **Discard** to cancel and wait for the turn to end.

An invalid response shows a bounded issue. Use **Edit document** to repair it and check it again. **Save source** requires a Ready document and publishes `sources/ID/workflow.json` exclusively. **Inspect publication** reopens the identity and compares its exact bytes. If the document is editable, you can separately choose **Create editable copy**.

## Revise an editable copy

Choose **Revise existing**, enter the source ID and the branch's literal node ID, then choose **Load copy**. If an editable copy is missing, choose **Create editable copy** and verify the two allowed literals before requesting a change. At generation the description and those two choices are sent to the drafting executable. The app derives the document from the chosen literal and shows the change and the proposed document. You can select the other permissible change and recheck before **Save revision**.

A stale source, copy, or asset requires another inspection. Saving a revision never rebases or repeats the generation. If a save reports that publication may be unsynced, use **Inspect publication**. The app blocks resubmission for that authoring session. Structural changes require a fresh source ID.
