"""Cognito post-confirmation trigger: put new accounts in the app's group.

Cloudflare Access only admits members of the Cognito group named in
GROUP_NAME. Accounts created by self sign-up belong to no group, so this
trigger adds each one to that group as soon as its email address is
confirmed. The next sign-in's ID token then lists the group in
cognito:groups, and Access lets the user through.

Cognito also calls post-confirmation triggers after a forgotten-password
reset (PostConfirmation_ConfirmForgotPassword); those users already have
their groups, so only sign-up confirmations are handled.
"""

import os

import boto3

cognito = boto3.client("cognito-idp")


def handler(event, context):
    """Add a newly confirmed user to GROUP_NAME.

    Args:
        event: The Cognito trigger event (userPoolId, userName,
            triggerSource).
        context: The Lambda context (unused).

    Returns:
        The event, unchanged, as Cognito requires.
    """
    if event.get("triggerSource") == "PostConfirmation_ConfirmSignUp":
        cognito.admin_add_user_to_group(
            UserPoolId=event["userPoolId"],
            Username=event["userName"],
            GroupName=os.environ["GROUP_NAME"],
        )
        print(f"Added {event['userName']} to {os.environ['GROUP_NAME']}")
    return event
